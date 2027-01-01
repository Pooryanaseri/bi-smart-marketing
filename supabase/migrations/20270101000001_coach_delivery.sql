-- +migrate Up
SET LOCAL lock_timeout='5s';
CREATE TABLE app.coach_limits(
 person uuid PRIMARY KEY, maximum integer NOT NULL CHECK(maximum BETWEEN 0 AND 100000),
 changed_by uuid NOT NULL, changed_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE app.coach_samples(
 actor uuid NOT NULL, sample uuid NOT NULL, store uuid NOT NULL REFERENCES public.sellers(id) ON DELETE CASCADE,
 category smallint NOT NULL CHECK(category BETWEEN 0 AND 12), seconds int NOT NULL CHECK(seconds BETWEEN 1 AND 86400),
 ok boolean NOT NULL, logged timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(actor,sample));
CREATE INDEX coach_recent ON app.coach_samples(actor,logged);
ALTER TABLE app.coach_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.coach_samples ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.coach_limits,app.coach_samples FROM PUBLIC,authenticated,anon,app_definer,app_worker;
CREATE FUNCTION app.manage_capacity(person_id uuid,maximum_stores integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF public.support_role_live() IS DISTINCT FROM 'admin' OR app.current_user_id() IS NULL THEN
   RAISE EXCEPTION 'تعیین ظرفیت فقط با مدیر اپ است.' USING ERRCODE='42501'; END IF;
 IF NOT EXISTS(SELECT FROM app.kimia_team WHERE kind='agent' AND user_id=person_id AND removed_at IS NULL)
 AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=person_id AND role='support' AND status='active')
 THEN RAISE EXCEPTION 'مربی یافت نشد.'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(person_id::text,861));
 INSERT INTO app.coach_limits(person,maximum,changed_by) VALUES(person_id,maximum_stores,app.current_user_id())
 ON CONFLICT(person) DO UPDATE SET maximum=excluded.maximum,changed_by=excluded.changed_by,changed_at=now();
END $$;
CREATE FUNCTION app.capacity_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE cap int;
BEGIN
 IF NEW.role<>'support' OR NEW.status<>'active' THEN RETURN NEW; END IF;
 IF TG_OP='UPDATE' AND OLD.role='support' AND OLD.status='active' AND OLD.user_id=NEW.user_id AND OLD.seller_id=NEW.seller_id THEN RETURN NEW; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(NEW.user_id::text,861));
 SELECT maximum INTO cap FROM app.coach_limits WHERE person=NEW.user_id;
 IF cap IS NOT NULL AND (SELECT count(*) FROM public.seller_members WHERE user_id=NEW.user_id AND role='support' AND status='active')>cap
 THEN RAISE EXCEPTION 'ظرفیت مربی تکمیل است. فروشگاه دیگری آزاد کنید یا با مدیر اپ هماهنگ کنید.' USING ERRCODE='22023'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER enforce_coach_capacity AFTER INSERT OR UPDATE OF status,role,user_id,seller_id ON public.seller_members
 FOR EACH ROW EXECUTE FUNCTION app.capacity_guard();
CREATE FUNCTION app.coach_sample(token uuid,kind_no integer,duration_seconds integer,successful boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT EXISTS(SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id()
 AND m.role='support' AND m.status='active' AND NOT ('tasks'=ANY(m.support_blocks)))
 OR app.claimed_membership_role() IS DISTINCT FROM 'support' THEN RAISE EXCEPTION 'ثبت زمان مجاز نیست.' USING ERRCODE='42501'; END IF;
 INSERT INTO app.coach_samples(actor,sample,store,category,seconds,ok)
 VALUES(app.current_user_id(),token,app.current_seller_id(),kind_no,duration_seconds,successful) ON CONFLICT DO NOTHING;
END $$;
CREATE FUNCTION app.capacity_list() RETURNS TABLE(person uuid,maximum int,used int,samples jsonb,coach_label text,store_label text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 WITH people AS (
 SELECT user_id FROM app.kimia_team WHERE kind='agent' AND removed_at IS NULL AND
 (public.support_role_live()='admin' OR (public.support_role_live()='lead' AND supervisor_id=app.current_user_id()))
 UNION SELECT user_id FROM public.seller_members WHERE role='support' AND status='active' AND public.support_role_live()='admin')
 SELECT p.user_id,c.maximum,(SELECT count(*)::int FROM public.seller_members WHERE user_id=p.user_id AND status='active' AND role='support'),
 (SELECT jsonb_agg(to_jsonb(q)) FROM (SELECT category,count(*) n,sum(seconds) seconds,count(*) filter(where ok) done
 FROM app.coach_samples WHERE actor=p.user_id AND logged>=now()-interval '30 days' GROUP BY category ORDER BY category) q),
 (SELECT max(nullif(btrim(m.display_name),'')) FROM public.seller_members m WHERE m.user_id=p.user_id AND m.status='active' AND m.role='support'),
 (SELECT s.name FROM public.seller_members m JOIN public.sellers s ON s.id=m.seller_id
  WHERE m.user_id=p.user_id AND m.status='active' AND m.role='support' ORDER BY s.name,s.id LIMIT 1)
 FROM people p LEFT JOIN app.coach_limits c ON c.person=p.user_id
$$;
ALTER TABLE public.service_journeys ADD COLUMN useful_at timestamptz,
 ADD CONSTRAINT journey_useful_seen CHECK(useful_at IS NULL OR (opened_at IS NOT NULL AND delivered_at IS NOT NULL));
GRANT UPDATE(useful_at) ON public.service_journeys TO authenticated;
CREATE FUNCTION app.pilot_evidence(ids uuid[], cutoff date) RETURNS TABLE(store_id uuid,started timestamptz,opened timestamptz,external_delivery timestamptz,received timestamptz,acted timestamptz,first_sale timestamptz,useful timestamptz,first_result timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT j.seller_id,j.started_at,CASE WHEN j.opened_at<app.day_start(cutoff) THEN j.opened_at END,
 CASE WHEN j.external_at<app.day_start(cutoff) THEN j.external_at END,
 CASE WHEN j.delivered_at<app.day_start(cutoff) THEN j.delivered_at END,
 CASE WHEN j.acted_at<app.day_start(cutoff) THEN j.acted_at END,
 (SELECT min(i.purchased_at) FROM public.v_valid_invoices i WHERE i.seller_id=j.seller_id AND i.status='completed' AND i.purchased_at<app.day_start(cutoff)),
 CASE WHEN j.useful_at<app.day_start(cutoff) THEN j.useful_at END,
 (SELECT min(r.modified) FROM public.coach_reviews r WHERE r.seller_id=j.seller_id AND r.kind='plan' AND r.state='done'
 AND r.modified>=j.started_at AND r.modified<app.day_start(cutoff) AND nullif(btrim(r.body#>>'{result,note}'),'') IS NOT NULL)
 FROM public.service_journeys j WHERE public.support_role_live()='admin' AND j.seller_id=ANY(ids) AND j.started_at<app.day_start(cutoff)
$$;
REVOKE ALL ON FUNCTION app.manage_capacity(uuid,int),app.capacity_guard(),app.coach_sample(uuid,int,int,boolean),app.capacity_list(),app.pilot_evidence(uuid[],date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.manage_capacity(uuid,int),app.coach_sample(uuid,int,int,boolean),app.capacity_list(),app.pilot_evidence(uuid[],date) TO authenticated;

ALTER TABLE public.inquiries ADD COLUMN responsible_id uuid;
CREATE INDEX inquiry_by_responsible ON public.inquiries(seller_id,responsible_id,requested_on) WHERE status='open';
CREATE INDEX inquiry_by_invoice ON public.inquiries(seller_id,converted_invoice_id) WHERE converted_invoice_id IS NOT NULL;
CREATE FUNCTION app.inquiry_team() RETURNS TABLE(person uuid,position_key text,label text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT m.user_id,m.role::text,coalesce(nullif(m.display_name,''),left(m.user_id::text,6)) FROM public.seller_members m
 WHERE m.seller_id=app.current_seller_id() AND m.status='active'
 AND EXISTS(SELECT FROM public.seller_members a WHERE a.seller_id=m.seller_id AND a.user_id=app.current_user_id() AND a.status='active' AND a.role IN ('owner','staff'))
 AND (m.role='owner' OR (m.role='staff' AND NOT m.pos_only) OR
 (m.role='support' AND m.support_data AND NOT(m.support_blocks && ARRAY['tasks','customers','marketing','sales','assistant'])))
$$;
REVOKE ALL ON FUNCTION app.inquiry_team() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.inquiry_team() TO authenticated,app_definer;
WITH ranked AS (
 SELECT i.id,row_number() over(partition by i.seller_id,i.converted_invoice_id order by i.bought_asked_product desc nulls last,i.created_at desc,i.id) n
 FROM public.inquiries i WHERE converted_invoice_id IS NOT NULL)
UPDATE public.inquiries i SET converted_invoice_id=NULL,bought_asked_product=NULL,
 status=CASE WHEN outcome='bought' THEN 'converted' ELSE 'closed' END
FROM ranked r WHERE i.id=r.id AND r.n>1;
ALTER TABLE public.market_sources ADD COLUMN matched_id uuid,ADD COLUMN matched_at timestamptz,
 ADD COLUMN matched_name text, ADD COLUMN matched_sku text;
GRANT UPDATE(matched_id,matched_at,matched_name,matched_sku) ON public.market_sources TO authenticated;
CREATE FUNCTION app.market_allowed(track uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM public.competitor_tracking t JOIN public.products p ON p.seller_id=t.seller_id AND p.id=t.product_id
 WHERE t.id=track AND t.seller_id=app.current_seller_id() AND
 (NOT EXISTS(SELECT FROM public.market_sources m WHERE m.seller_id=t.seller_id AND m.kind='web' AND m.url=t.source_url)
 OR (p.is_active AND p.sale_price>0 AND t.status='active' AND t.error_count=0 AND t.availability='in_stock'
 AND t.checked_at BETWEEN now()-interval '7 days' AND now()
 AND EXISTS(SELECT FROM public.competitor_connectors c WHERE c.seller_id=t.seller_id AND c.source=t.source AND c.enabled AND c.adapter='web_page')
 AND EXISTS(SELECT FROM public.competitor_price_observations o WHERE o.seller_id=t.seller_id AND o.tracking_id=t.id
 AND o.observed_at=t.checked_at AND o.price=t.current_price AND o.availability='in_stock' AND o.origin LIKE 'adapter:%')
 AND EXISTS(SELECT FROM public.market_sources m WHERE m.seller_id=t.seller_id AND m.url=t.source_url AND m.kind='web'
 AND m.matched_id=t.id AND m.matched_name=p.name AND m.matched_sku IS NOT DISTINCT FROM p.sku
 AND m.matched_at BETWEEN now()-interval '30 days' AND now()))))
$$;
REVOKE ALL ON FUNCTION app.market_allowed(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.market_allowed(uuid) TO authenticated,app_definer,app_worker;
GRANT SELECT(seller_id,url,kind,matched_id,matched_at,matched_name,matched_sku) ON public.market_sources TO app_definer;
CREATE POLICY market_match_tenant ON public.market_sources FOR SELECT TO app_definer USING(seller_id=(SELECT app.current_seller_id()));
GRANT CREATE ON SCHEMA app TO app_definer;
ALTER FUNCTION app.market_allowed(uuid) OWNER TO app_definer;
ALTER FUNCTION app.inquiry_team() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA app FROM app_definer;
CREATE OR REPLACE FUNCTION public.competitor_alerts(p_as_of date)
 RETURNS TABLE(tracking_id uuid, product_id uuid, sku text, product_name text, competitor_name text, source text, our_price numeric, cost_price numeric, competitor_price numeric, previous_price numeric, gap_pct numeric, change_pct numeric, availability text, checked_at timestamp with time zone, alert text, recommendation text, margin_if_matched numeric, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT s.competitor_gap_pct FROM public.analytics_settings s), 3) AS gap,
           coalesce((SELECT s.competitor_change_pct FROM public.analytics_settings s), 5) AS chg,
           coalesce((SELECT s.competitor_stale_days FROM public.analytics_settings s), 7) AS stale_days
  ), bundles AS (
    SELECT DISTINCT bc.antecedent_product_id AS pid FROM public.bundle_candidates(p_as_of) bc
  ), t AS (
    SELECT ct.*, p.sku AS psku, p.name AS pname, p.sale_price, p.decision_cost AS pcost,
           round(100 * (p.sale_price - ct.current_price) / nullif(p.sale_price, 0), 2) AS gap,
           round(100 * (ct.current_price - ct.last_price) / nullif(ct.last_price, 0), 2) AS chg
    FROM public.competitor_tracking ct
    JOIN public.products p ON p.seller_id = ct.seller_id AND p.id = ct.product_id
    WHERE ct.status IN ('active', 'error') AND ct.current_price IS NOT NULL AND app.market_allowed(ct.id)
  ), a AS (
    SELECT t.*, cfg.gap AS gap_t, cfg.chg AS chg_t, cfg.stale_days,
           CASE WHEN t.checked_at < app.day_start(p_as_of) - make_interval(days => cfg.stale_days) THEN 'stale'
                WHEN t.gap >= cfg.gap AND t.availability <> 'out_of_stock' THEN 'competitor_lower'
                WHEN abs(coalesce(t.chg, 0)) >= cfg.chg THEN 'significant_change'
                ELSE 'none' END AS alert
    FROM t CROSS JOIN cfg
  )
  SELECT a.id, a.product_id, a.psku, a.pname, a.competitor_name, a.source, a.sale_price, a.pcost, a.current_price, a.last_price, a.gap, a.chg,
         a.availability, a.checked_at, a.alert,
         CASE WHEN a.alert = 'stale' THEN 'refresh_price'
              WHEN a.alert = 'none' OR a.availability = 'out_of_stock' OR a.gap < a.gap_t THEN 'no_action'
              WHEN a.current_price - a.pcost <= 0 THEN 'service_perk'
              WHEN EXISTS (SELECT 1 FROM bundles b WHERE b.pid = a.product_id) THEN 'bundle'
              ELSE 'price_review' END,
         a.current_price - a.pcost,
         jsonb_build_object(
           'gap_pct', 'our price − competitor price, as % of our price (positive = competitor cheaper)',
           'thresholds', jsonb_build_object('gap_pct', a.gap_t, 'change_pct', a.chg_t, 'stale_days', a.stale_days),
           'margin_if_matched', 'competitor price − our cost: at or below 0 a price match loses money on every unit',
           'rule', 'no_action | refresh_price | service_perk | bundle | price_review; the price is never changed automatically (PDF §17)',
           'observed', jsonb_build_object('current', a.current_price, 'previous', a.last_price, 'checked_at', a.checked_at, 'availability', a.availability))
  FROM a
  ORDER BY CASE a.alert WHEN 'competitor_lower' THEN 0 WHEN 'significant_change' THEN 1 WHEN 'stale' THEN 2 ELSE 3 END, a.gap DESC NULLS LAST
$function$;
CREATE OR REPLACE FUNCTION app.inquiry_matches(lo timestamptz, hi timestamptz)
RETURNS TABLE(request_id uuid,sale uuid,conv boolean,exact_item boolean,mature boolean)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=''
AS $function$
 WITH requests AS (
   SELECT id,customer_id,product_id,created_at,converted_invoice_id,seller_id,
   (select app.day_start(least((q.created_at at time zone app.business_tz())::date+400,greatest(h.due,h.decision_on)+15))
    from public.hub_contacts h where h.inquiry_id=q.id and h.seller_id=q.seller_id and h.stage<>'lost' and greatest(h.due,h.decision_on) is not null) extended
   FROM public.inquiries q WHERE seller_id=app.current_seller_id()
   AND created_at>=lo-interval '14 days' AND created_at<hi
 ), ranked AS (
   SELECT i.id request_id,v.id sale,v.purchased_at,match.same_product,
     v.purchased_at<i.created_at+interval '14 days' timely,
     row_number() over(partition by v.id order by
       (v.id=i.converted_invoice_id) desc nulls last,
       (v.purchased_at<i.created_at+interval '14 days') desc,match.same_product desc,i.created_at desc,i.id) priority
   FROM requests i JOIN public.v_valid_invoices v ON v.seller_id=i.seller_id AND v.customer_id=i.customer_id
   AND v.status='completed' AND v.purchased_at>=greatest(i.created_at,lo) AND v.purchased_at<hi
   AND (v.purchased_at<i.created_at+interval '14 days' OR v.id=i.converted_invoice_id OR v.purchased_at<i.extended)
   AND NOT EXISTS (SELECT FROM public.inquiries used WHERE used.seller_id=v.seller_id AND used.converted_invoice_id=v.id AND used.created_at<lo-interval '14 days')
   CROSS JOIN LATERAL (SELECT EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id
     AND it.invoice_id=v.id AND it.product_id=i.product_id) same_product) match
 ), chosen AS (
   SELECT DISTINCT ON (request_id) * FROM ranked WHERE priority=1
   ORDER BY request_id,timely DESC,same_product DESC,purchased_at,sale
 )
 SELECT i.id,c.sale,coalesce(c.timely,false),coalesce(c.same_product,false),i.created_at+interval '14 days'<=hi
 FROM requests i LEFT JOIN chosen c ON c.request_id=i.id WHERE i.created_at>=lo
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
  v_model jsonb;
BEGIN
  v_model := app.growth_model(p_as_of);
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, a.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  WITH mapped AS MATERIALIZED (
    SELECT * FROM app.inquiry_matches(app.day_start(p_as_of-401),app.day_start(p_as_of))
  )
  UPDATE public.inquiries iq SET status='converted', converted_invoice_id=b.sale,bought_asked_product=b.exact_item
  FROM mapped b WHERE iq.seller_id=v_seller AND iq.id=b.request_id AND iq.status='open' AND b.sale IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND (requested_on IS NULL OR requested_on+14<p_as_of) AND created_at < app.day_start(p_as_of) - interval '30 days'
   AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=inquiries.id AND h.stage<>'lost'
    AND greatest(h.due,h.decision_on)+14>=p_as_of AND inquiries.created_at>=app.day_start(p_as_of-400));
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL, contact_label=NULL,intake=NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL OR iq.contact_label IS NOT NULL OR iq.intake IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=iq.id
        AND (h.stage='lost' OR h.due>p_as_of OR h.barrier IN ('time','budget','payment','trust','consult')))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1,
             coalesce(psb.band, 'unknown') AS ps_band
      FROM public.inquiries iq
      -- 0143 margin guardrail: a price-insensitive customer gets no discount offer
      LEFT JOIN public.price_sensitivity(p_as_of) psb ON psb.customer_id = iq.customer_id
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             WHEN b.ps_band = 'low' THEN 'این مشتری به قیمت حساس نیست؛ تخفیف سود را کم می‌کند و پیشنهاد تخفیف فرستاده نمی‌شود. پیگیری بدون تخفیف و معرفی کالای مکمل کافی است.'
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.ps_band = 'low' THEN 'price_sensitivity_low' WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object('price_sensitivity', jsonb_build_object('band', b.ps_band,
            'rule', 'no automated discount for a price-insensitive customer (0143, GR-06); the follow-up without discount still goes'),
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN NULL WHEN b.ps_band = 'low' THEN 'no action: price_sensitivity_low' ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id)
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
       AND (r.segment IN ('At Risk','Churned') OR (r.lifetime_orders=1 AND r.segment NOT IN ('New','VIP'))) THEN NULL
      WHEN NOT (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
        AND r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1 OR (p.ps_band = 'low' AND p.step <= 3)) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE CASE WHEN sh.step >= 2 AND sh.ps_band = 'low'
                      THEN 'پیام ارزش‌افزوده بدون تخفیف (مشتری به قیمت حساس نیست): خدمت ویژه، خبر کالای تازه یا کالای مکمل خرید قبلی.'
                      ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable,
          'margin_guardrail', CASE WHEN sh.ps_band = 'low' THEN 'price-insensitive: no discount or credit; a value-add message instead (0143)' END) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, lb.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*,x.sale,x.conv,x.exact_item,x.mature
    FROM app.inquiry_matches(app.day_start(p_as_of-p_days),app.day_start(p_as_of)) x
    JOIN public.inquiries i ON i.id=x.request_id AND i.seller_id=app.current_seller_id()
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(customer_id)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q WHERE mature GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(customer_id)::int, count(*) FILTER (WHERE conv)::int FROM q WHERE mature GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.mature AND q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv AND mature),
    'mature',(SELECT count(*) FROM q WHERE mature),
    'eligible',(SELECT count(customer_id) FROM q WHERE mature),
    'buyers',(SELECT count(distinct customer_id) FROM q WHERE conv AND mature),
    'orders',(SELECT count(distinct sale) FROM q WHERE conv AND mature),
    'same_item',(SELECT count(*) FROM q WHERE conv AND mature AND exact_item),
    'alternative',(SELECT count(*) FROM q WHERE conv AND mature AND product_id IS NOT NULL AND NOT exact_item),
    'late',(SELECT count(*) FROM q WHERE sale IS NOT NULL AND NOT conv),
    'declared',(SELECT count(*) FROM q WHERE outcome='bought' AND sale IS NULL),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'recoverable',(SELECT count(distinct coalesce(q.customer_id::text,'ig:'||lower(q.contact_handle)))
      FROM q LEFT JOIN public.customers c ON c.id=q.customer_id AND c.seller_id=q.seller_id
      WHERE q.status='open' AND q.sale IS NULL AND q.outcome<>'bought' AND q.followed_up_at IS NULL
       AND (q.requested_on IS NULL OR q.requested_on<=p_as_of)
       AND NOT EXISTS(SELECT FROM public.hub_contacts h WHERE h.seller_id=q.seller_id AND h.inquiry_id=q.id AND (h.stage='lost' OR h.due>p_as_of))
       AND ((c.consent_sms AND NOT c.archived_for_marketing AND c.erased_at IS NULL AND c.sms_undeliverable_at IS NULL AND nullif(c.phone,'') IS NOT NULL)
         OR (nullif(q.contact_handle,'') IS NOT NULL AND NOT coalesce(c.archived_for_marketing,false) AND c.erased_at IS NULL))),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / nullif(n,0), 4), 'lo', round(case when n>0 then app.wilson_lo(x, n) end, 4), 'hi', round(case when n>0 then app.wilson_hi(x, n) end, 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a uniquely attributed completed invoice of the person within 14 days after a mature inquiry; '
            'lost demand = asked while out of stock')
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer; u_ids uuid[]; u_gap numeric; u_n integer; u_val numeric; s_lost numeric; s_n integer; s_now integer; s_val numeric;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- 0196: buy cheaper — a product whose last purchase cost more than another supplier charged in 180 days (over 3%):
  -- (last cost − that supplier's cost) × units sold a month, half assumed recovered. One remedy per product, and this
  -- one first (it costs the customers nothing): such products are left out of the price tool and of the leaks below.
  -- The owner's books, through app.purchase_gaps (totals only): the same for the owner and the supporter.
  u_ids := '{}'; u_gap := 0; u_n := 0;
  IF app.sees_owner_views() THEN
    SELECT coalesce(array_agg(x.product_id), '{}'), coalesce(round(sum(x.monthly)), 0), count(*) INTO u_ids, u_gap, u_n FROM app.purchase_gaps(p_as_of) x;
  END IF;
  u_val := round(u_gap * 0.5);

  -- 0197: sales lost to empty shelves in 90 days (products whose stock is tracked), a month, half assumed recovered by
  -- reordering in time
  SELECT coalesce(sum(x.lost_profit), 0), count(*), count(*) FILTER (WHERE x.out_now) INTO s_lost, s_n, s_now FROM app.stockout_losses(p_as_of) x;
  s_val := round(s_lost / 3 * 0.5);

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0 AND NOT (product_id = ANY (u_ids));
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'recoverable')::integer, 0);
  IF coalesce((v_inq ->> 'eligible')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'eligible')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids)) AND NOT (p.id = ANY (u_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5),
    jsonb_build_object('key', 'costs', 'monthly', u_val, 'basis', CASE WHEN u_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', u_n, 'gap', u_gap, 'rate', 0.5),
    jsonb_build_object('key', 'stockouts', 'monthly', s_val, 'basis', CASE WHEN s_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', s_n, 'out_now', s_now, 'lost_90', s_lost, 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val + u_val + s_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.record_inquiry(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  v_channel text := p ->> 'channel';
  v_product uuid;
  v_text    text := nullif(btrim(coalesce(p ->> 'product_text', '')), '');
  v_phone   text := app.normalize_phone(p ->> 'phone');
  v_handle  text := nullif(lower(ltrim(btrim(coalesce(p ->> 'handle', '')), '@')), '');
  v_name    text := nullif(btrim(coalesce(p ->> 'name', '')), '');
  v_cust    uuid;
  v_created boolean := false;
  v_stock   boolean;
  v_consent text := 'none';
  v_id      uuid;
  v_key uuid := nullif(p->>'entry_key','')::uuid;
  v_again public.inquiries%ROWTYPE;
  captured timestamptz:=coalesce(nullif(p->>'captured_at','')::timestamptz,now());
  responsible uuid:=nullif(p->>'responsible','')::uuid;
BEGIN
  IF v_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text||v_key::text,34));
    SELECT * INTO v_again FROM public.inquiries WHERE seller_id=v_seller AND entry_key=v_key;
    IF FOUND THEN RETURN jsonb_build_object('inquiry_id',v_again.id,'customer_id',v_again.customer_id,'customer_created',false,'consent',v_again.consent_request,'in_stock',v_again.in_stock); END IF;
  END IF;
  IF captured>now()+interval '5 minutes' OR captured<now()-interval '400 days' THEN
    RAISE EXCEPTION 'زمان مراجعه معتبر نیست.' USING ERRCODE='22023'; END IF;
  IF responsible IS NOT NULL AND NOT EXISTS(SELECT FROM app.inquiry_team() t WHERE t.person=responsible) THEN
    RAISE EXCEPTION 'مسئول انتخابی دیگر در دسترس نیست.' USING ERRCODE='22023'; END IF;
  IF v_channel IS NULL OR v_channel NOT IN ('in_store', 'instagram_dm', 'phone', 'website', 'other') THEN
    RAISE EXCEPTION 'unknown channel' USING ERRCODE = '22023';
  END IF;
  IF nullif(p ->> 'product_id', '') IS NOT NULL THEN
    SELECT id INTO v_product FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
    IF v_product IS NULL THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = '22023'; END IF;
  ELSIF v_text IS NULL THEN
    RAISE EXCEPTION 'which product was asked about?' USING ERRCODE = '22023';
  END IF;
  IF btrim(coalesce(p ->> 'phone', '')) <> '' AND v_phone IS NULL THEN
    RAISE EXCEPTION 'not a mobile number' USING ERRCODE = '22023';
  END IF;
  IF v_handle IS NOT NULL AND v_handle !~ '^[a-z0-9._]{1,30}$' THEN
    RAISE EXCEPTION 'not an Instagram username' USING ERRCODE = '22023';
  END IF;
  IF length(v_name) > 80 THEN RAISE EXCEPTION 'name too long' USING ERRCODE = '22023'; END IF;

  IF v_phone IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text||v_phone,0));
    SELECT id INTO v_cust FROM public.customers
     WHERE seller_id = v_seller AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
    IF v_cust IS NULL THEN
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel)
      VALUES (v_seller, 'INQ-' || replace(gen_random_uuid()::text,'-',''), v_name, '0' || substr(v_phone, 4),
              CASE WHEN p->>'source' LIKE '%اینستاگرام%' THEN 'instagram'
              WHEN p->>'source' LIKE '%سایت%' THEN 'direct' ELSE CASE v_channel WHEN 'in_store' THEN 'offline' WHEN 'phone' THEN 'offline' WHEN 'instagram_dm' THEN 'instagram'
                             WHEN 'website' THEN 'direct' ELSE 'other' END END)
      ON CONFLICT (seller_id, code) DO NOTHING
      RETURNING id INTO v_cust;
      v_created := v_cust IS NOT NULL;
      IF v_cust IS NULL THEN
        SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm=v_phone AND erased_at IS NULL;
      END IF;
    END IF;
  END IF;

  IF v_product IS NOT NULL THEN
    v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = v_product), 0) > 0;
  END IF;

  INSERT INTO public.inquiries (created_at,responsible_id,seller_id, customer_id, contact_handle, channel, product_id, product_text, asked, quoted_price,
                                in_stock, outcome, note, status, created_by,entry_key,contact_label,requested_on,intake)
  VALUES (least(captured,now()),responsible,v_seller, v_cust, v_handle, v_channel, v_product, CASE WHEN v_product IS NULL THEN left(v_text, 120) END,
          coalesce(nullif(p ->> 'asked', ''), 'availability'), app.parse_amount(p ->> 'quoted_price'), v_stock,
          coalesce(nullif(p ->> 'outcome', ''), 'thinking'), left(nullif(btrim(coalesce(p ->> 'note', '')), ''), 200),
          CASE WHEN p ->> 'outcome' = 'bought' THEN 'converted' ELSE 'open' END, app.current_user_id(),v_key,CASE WHEN v_phone IS NULL THEN v_name END,nullif(p->>'requested_on','')::date,
          jsonb_strip_nulls(jsonb_build_object('need',left(p->>'need',100),'barrier',left(p->>'barrier',100),
          'payment',left(p->>'payment',80),'capacity',left(p->>'capacity',50),'timing',left(p->>'timing',32),
          'source',left(p->>'source',100),'assignee',left(p->>'assignee',32))))
  RETURNING id INTO v_id;

  IF coalesce((p ->> 'sms_permission')::boolean, false) AND v_cust IS NOT NULL THEN
    IF app.current_seller_role() = 'owner' THEN
      BEGIN
        PERFORM public.set_channel_consent(v_cust, 'sms', true, format('اجازه شفاهی در استعلام %s', v_id));
        v_consent := 'confirmed';
      EXCEPTION WHEN sqlstate 'P0002' THEN v_consent := 'declined';     -- archived for marketing: never re-granted here
      END;
    ELSE
      v_consent := 'pending';
    END IF;
    UPDATE public.inquiries SET consent_request = v_consent WHERE seller_id = v_seller AND id = v_id;
  END IF;
  RETURN jsonb_build_object('inquiry_id', v_id, 'customer_id', v_cust, 'customer_created', v_created, 'consent', v_consent, 'in_stock', v_stock);
END
$function$;

-- +migrate Down
DO $$ BEGIN IF (EXISTS(SELECT FROM public.service_journeys WHERE useful_at IS NOT NULL) OR EXISTS(SELECT FROM app.coach_samples) OR EXISTS(SELECT FROM app.coach_limits) OR EXISTS(SELECT FROM public.inquiries WHERE responsible_id IS NOT NULL)) AND coalesce(current_setting('migrate.allow_data_loss',true),'')<>'on' THEN RAISE EXCEPTION 'Preserve coaching data before downgrade'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.competitor_alerts(p_as_of date)
 RETURNS TABLE(tracking_id uuid, product_id uuid, sku text, product_name text, competitor_name text, source text, our_price numeric, cost_price numeric, competitor_price numeric, previous_price numeric, gap_pct numeric, change_pct numeric, availability text, checked_at timestamp with time zone, alert text, recommendation text, margin_if_matched numeric, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT s.competitor_gap_pct FROM public.analytics_settings s), 3) AS gap,
           coalesce((SELECT s.competitor_change_pct FROM public.analytics_settings s), 5) AS chg,
           coalesce((SELECT s.competitor_stale_days FROM public.analytics_settings s), 7) AS stale_days
  ), bundles AS (
    SELECT DISTINCT bc.antecedent_product_id AS pid FROM public.bundle_candidates(p_as_of) bc
  ), t AS (
    SELECT ct.*, p.sku AS psku, p.name AS pname, p.sale_price, p.decision_cost AS pcost,
           round(100 * (p.sale_price - ct.current_price) / nullif(p.sale_price, 0), 2) AS gap,
           round(100 * (ct.current_price - ct.last_price) / nullif(ct.last_price, 0), 2) AS chg
    FROM public.competitor_tracking ct
    JOIN public.products p ON p.seller_id = ct.seller_id AND p.id = ct.product_id
    WHERE ct.status IN ('active', 'error') AND ct.current_price IS NOT NULL
  ), a AS (
    SELECT t.*, cfg.gap AS gap_t, cfg.chg AS chg_t, cfg.stale_days,
           CASE WHEN t.checked_at < app.day_start(p_as_of) - make_interval(days => cfg.stale_days) THEN 'stale'
                WHEN t.gap >= cfg.gap AND t.availability <> 'out_of_stock' THEN 'competitor_lower'
                WHEN abs(coalesce(t.chg, 0)) >= cfg.chg THEN 'significant_change'
                ELSE 'none' END AS alert
    FROM t CROSS JOIN cfg
  )
  SELECT a.id, a.product_id, a.psku, a.pname, a.competitor_name, a.source, a.sale_price, a.pcost, a.current_price, a.last_price, a.gap, a.chg,
         a.availability, a.checked_at, a.alert,
         CASE WHEN a.alert = 'stale' THEN 'refresh_price'
              WHEN a.alert = 'none' OR a.availability = 'out_of_stock' OR a.gap < a.gap_t THEN 'no_action'
              WHEN a.current_price - a.pcost <= 0 THEN 'service_perk'
              WHEN EXISTS (SELECT 1 FROM bundles b WHERE b.pid = a.product_id) THEN 'bundle'
              ELSE 'price_review' END,
         a.current_price - a.pcost,
         jsonb_build_object(
           'gap_pct', 'our price − competitor price, as % of our price (positive = competitor cheaper)',
           'thresholds', jsonb_build_object('gap_pct', a.gap_t, 'change_pct', a.chg_t, 'stale_days', a.stale_days),
           'margin_if_matched', 'competitor price − our cost: at or below 0 a price match loses money on every unit',
           'rule', 'no_action | refresh_price | service_perk | bundle | price_review; the price is never changed automatically (PDF §17)',
           'observed', jsonb_build_object('current', a.current_price, 'previous', a.last_price, 'checked_at', a.checked_at, 'availability', a.availability))
  FROM a
  ORDER BY CASE a.alert WHEN 'competitor_lower' THEN 0 WHEN 'significant_change' THEN 1 WHEN 'stale' THEN 2 ELSE 3 END, a.gap DESC NULLS LAST
$function$;

CREATE OR REPLACE FUNCTION app.inquiry_matches(lo timestamptz, hi timestamptz)
RETURNS TABLE(request_id uuid,sale uuid,conv boolean,exact_item boolean,mature boolean)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=''
AS $function$
 WITH requests AS (
   SELECT id,customer_id,product_id,created_at,converted_invoice_id,seller_id
   FROM public.inquiries WHERE seller_id=app.current_seller_id()
   AND created_at>=lo-interval '14 days' AND created_at<hi
 ), ranked AS (
   SELECT i.id request_id,v.id sale,v.purchased_at,match.same_product,
     v.purchased_at<i.created_at+interval '14 days' timely,
     row_number() over(partition by v.id order by
       (v.purchased_at<i.created_at+interval '14 days') desc,
       (v.id=i.converted_invoice_id) desc nulls last,match.same_product desc,i.created_at desc,i.id) priority
   FROM requests i JOIN public.v_valid_invoices v ON v.seller_id=i.seller_id AND v.customer_id=i.customer_id
   AND v.status='completed' AND v.purchased_at>=greatest(i.created_at,lo) AND v.purchased_at<hi
   AND (v.purchased_at<i.created_at+interval '14 days' OR v.id=i.converted_invoice_id)
   CROSS JOIN LATERAL (SELECT EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id
     AND it.invoice_id=v.id AND it.product_id=i.product_id) same_product) match
 ), chosen AS (
   SELECT DISTINCT ON (request_id) * FROM ranked WHERE priority=1
   ORDER BY request_id,timely DESC,same_product DESC,purchased_at,sale
 )
 SELECT i.id,c.sale,coalesce(c.timely,false),coalesce(c.same_product,false),i.created_at+interval '14 days'<=hi
 FROM requests i LEFT JOIN chosen c ON c.request_id=i.id WHERE i.created_at>=lo
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
  v_model jsonb;
BEGIN
  v_model := app.growth_model(p_as_of);
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, a.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  UPDATE public.inquiries iq SET status = 'converted', converted_invoice_id = b.inv,
         bought_asked_product = EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = b.inv
                                          AND it.product_id = iq.product_id)
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.created_at
                          AND i.purchased_at < greatest(o.created_at + interval '14 days',
                          (select app.day_start(least((o.created_at at time zone app.business_tz())::date+400,greatest(h.due,h.decision_on)+15))
                          from public.hub_contacts h where h.inquiry_id=o.id and h.seller_id=v_seller and h.stage<>'lost' and greatest(h.due,h.decision_on) is not null)) AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.inquiries o WHERE o.seller_id = v_seller AND o.status = 'open' AND o.customer_id IS NOT NULL) b
   WHERE iq.seller_id = v_seller AND iq.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND (requested_on IS NULL OR requested_on+14<p_as_of) AND created_at < app.day_start(p_as_of) - interval '30 days'
   AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=inquiries.id AND h.stage<>'lost'
    AND greatest(h.due,h.decision_on)+14>=p_as_of AND inquiries.created_at>=app.day_start(p_as_of-400));
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL, contact_label=NULL,intake=NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL OR iq.contact_label IS NOT NULL OR iq.intake IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=iq.id
        AND (h.stage='lost' OR h.due>p_as_of OR h.barrier IN ('time','budget','payment','trust','consult')))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1,
             coalesce(psb.band, 'unknown') AS ps_band
      FROM public.inquiries iq
      -- 0143 margin guardrail: a price-insensitive customer gets no discount offer
      LEFT JOIN public.price_sensitivity(p_as_of) psb ON psb.customer_id = iq.customer_id
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             WHEN b.ps_band = 'low' THEN 'این مشتری به قیمت حساس نیست؛ تخفیف سود را کم می‌کند و پیشنهاد تخفیف فرستاده نمی‌شود. پیگیری بدون تخفیف و معرفی کالای مکمل کافی است.'
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.ps_band = 'low' THEN 'price_sensitivity_low' WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object('price_sensitivity', jsonb_build_object('band', b.ps_band,
            'rule', 'no automated discount for a price-insensitive customer (0143, GR-06); the follow-up without discount still goes'),
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN NULL WHEN b.ps_band = 'low' THEN 'no action: price_sensitivity_low' ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id)
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
       AND (r.segment IN ('At Risk','Churned') OR (r.lifetime_orders=1 AND r.segment NOT IN ('New','VIP'))) THEN NULL
      WHEN NOT (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
        AND r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1 OR (p.ps_band = 'low' AND p.step <= 3)) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE CASE WHEN sh.step >= 2 AND sh.ps_band = 'low'
                      THEN 'پیام ارزش‌افزوده بدون تخفیف (مشتری به قیمت حساس نیست): خدمت ویژه، خبر کالای تازه یا کالای مکمل خرید قبلی.'
                      ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable,
          'margin_guardrail', CASE WHEN sh.ps_band = 'low' THEN 'price-insensitive: no discount or credit; a value-add message instead (0143)' END) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, lb.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*,x.sale,x.conv,x.exact_item,x.mature
    FROM app.inquiry_matches(app.day_start(p_as_of-p_days),app.day_start(p_as_of)) x
    JOIN public.inquiries i ON i.id=x.request_id AND i.seller_id=app.current_seller_id()
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(customer_id)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q WHERE mature GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(customer_id)::int, count(*) FILTER (WHERE conv)::int FROM q WHERE mature GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.mature AND q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv AND mature),
    'mature',(SELECT count(*) FROM q WHERE mature),
    'eligible',(SELECT count(customer_id) FROM q WHERE mature),
    'buyers',(SELECT count(distinct customer_id) FROM q WHERE conv AND mature),
    'orders',(SELECT count(distinct sale) FROM q WHERE conv AND mature),
    'same_item',(SELECT count(*) FROM q WHERE conv AND mature AND exact_item),
    'alternative',(SELECT count(*) FROM q WHERE conv AND mature AND product_id IS NOT NULL AND NOT exact_item),
    'late',(SELECT count(*) FROM q WHERE sale IS NOT NULL AND NOT conv),
    'declared',(SELECT count(*) FROM q WHERE outcome='bought' AND sale IS NULL),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / nullif(n,0), 4), 'lo', round(case when n>0 then app.wilson_lo(x, n) end, 4), 'hi', round(case when n>0 then app.wilson_hi(x, n) end, 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a uniquely attributed completed invoice of the person within 14 days after a mature inquiry; '
            'lost demand = asked while out of stock')
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer; u_ids uuid[]; u_gap numeric; u_n integer; u_val numeric; s_lost numeric; s_n integer; s_now integer; s_val numeric;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- 0196: buy cheaper — a product whose last purchase cost more than another supplier charged in 180 days (over 3%):
  -- (last cost − that supplier's cost) × units sold a month, half assumed recovered. One remedy per product, and this
  -- one first (it costs the customers nothing): such products are left out of the price tool and of the leaks below.
  -- The owner's books, through app.purchase_gaps (totals only): the same for the owner and the supporter.
  u_ids := '{}'; u_gap := 0; u_n := 0;
  IF app.sees_owner_views() THEN
    SELECT coalesce(array_agg(x.product_id), '{}'), coalesce(round(sum(x.monthly)), 0), count(*) INTO u_ids, u_gap, u_n FROM app.purchase_gaps(p_as_of) x;
  END IF;
  u_val := round(u_gap * 0.5);

  -- 0197: sales lost to empty shelves in 90 days (products whose stock is tracked), a month, half assumed recovered by
  -- reordering in time
  SELECT coalesce(sum(x.lost_profit), 0), count(*), count(*) FILTER (WHERE x.out_now) INTO s_lost, s_n, s_now FROM app.stockout_losses(p_as_of) x;
  s_val := round(s_lost / 3 * 0.5);

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0 AND NOT (product_id = ANY (u_ids));
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'eligible')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'eligible')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids)) AND NOT (p.id = ANY (u_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5),
    jsonb_build_object('key', 'costs', 'monthly', u_val, 'basis', CASE WHEN u_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', u_n, 'gap', u_gap, 'rate', 0.5),
    jsonb_build_object('key', 'stockouts', 'monthly', s_val, 'basis', CASE WHEN s_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', s_n, 'out_now', s_now, 'lost_90', s_lost, 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val + u_val + s_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.record_inquiry(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  v_channel text := p ->> 'channel';
  v_product uuid;
  v_text    text := nullif(btrim(coalesce(p ->> 'product_text', '')), '');
  v_phone   text := app.normalize_phone(p ->> 'phone');
  v_handle  text := nullif(lower(ltrim(btrim(coalesce(p ->> 'handle', '')), '@')), '');
  v_name    text := nullif(btrim(coalesce(p ->> 'name', '')), '');
  v_cust    uuid;
  v_created boolean := false;
  v_stock   boolean;
  v_consent text := 'none';
  v_id      uuid;
  v_key uuid := nullif(p->>'entry_key','')::uuid;
  v_again public.inquiries%ROWTYPE;
BEGIN
  IF v_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text||v_key::text,34));
    SELECT * INTO v_again FROM public.inquiries WHERE seller_id=v_seller AND entry_key=v_key;
    IF FOUND THEN RETURN jsonb_build_object('inquiry_id',v_again.id,'customer_id',v_again.customer_id,'customer_created',false,'consent',v_again.consent_request,'in_stock',v_again.in_stock); END IF;
  END IF;
  IF v_channel IS NULL OR v_channel NOT IN ('in_store', 'instagram_dm', 'phone', 'website', 'other') THEN
    RAISE EXCEPTION 'unknown channel' USING ERRCODE = '22023';
  END IF;
  IF nullif(p ->> 'product_id', '') IS NOT NULL THEN
    SELECT id INTO v_product FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
    IF v_product IS NULL THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = '22023'; END IF;
  ELSIF v_text IS NULL THEN
    RAISE EXCEPTION 'which product was asked about?' USING ERRCODE = '22023';
  END IF;
  IF btrim(coalesce(p ->> 'phone', '')) <> '' AND v_phone IS NULL THEN
    RAISE EXCEPTION 'not a mobile number' USING ERRCODE = '22023';
  END IF;
  IF v_handle IS NOT NULL AND v_handle !~ '^[a-z0-9._]{1,30}$' THEN
    RAISE EXCEPTION 'not an Instagram username' USING ERRCODE = '22023';
  END IF;
  IF length(v_name) > 80 THEN RAISE EXCEPTION 'name too long' USING ERRCODE = '22023'; END IF;

  IF v_phone IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text||v_phone,0));
    SELECT id INTO v_cust FROM public.customers
     WHERE seller_id = v_seller AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
    IF v_cust IS NULL THEN
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel)
      VALUES (v_seller, 'INQ-' || replace(gen_random_uuid()::text,'-',''), v_name, '0' || substr(v_phone, 4),
              CASE WHEN p->>'source' LIKE '%اینستاگرام%' THEN 'instagram'
              WHEN p->>'source' LIKE '%سایت%' THEN 'direct' ELSE CASE v_channel WHEN 'in_store' THEN 'offline' WHEN 'phone' THEN 'offline' WHEN 'instagram_dm' THEN 'instagram'
                             WHEN 'website' THEN 'direct' ELSE 'other' END END)
      ON CONFLICT (seller_id, code) DO NOTHING
      RETURNING id INTO v_cust;
      v_created := v_cust IS NOT NULL;
      IF v_cust IS NULL THEN
        SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm=v_phone AND erased_at IS NULL;
      END IF;
    END IF;
  END IF;

  IF v_product IS NOT NULL THEN
    v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = v_product), 0) > 0;
  END IF;

  INSERT INTO public.inquiries (seller_id, customer_id, contact_handle, channel, product_id, product_text, asked, quoted_price,
                                in_stock, outcome, note, status, created_by,entry_key,contact_label,requested_on,intake)
  VALUES (v_seller, v_cust, v_handle, v_channel, v_product, CASE WHEN v_product IS NULL THEN left(v_text, 120) END,
          coalesce(nullif(p ->> 'asked', ''), 'availability'), app.parse_amount(p ->> 'quoted_price'), v_stock,
          coalesce(nullif(p ->> 'outcome', ''), 'thinking'), left(nullif(btrim(coalesce(p ->> 'note', '')), ''), 200),
          CASE WHEN p ->> 'outcome' = 'bought' THEN 'converted' ELSE 'open' END, app.current_user_id(),v_key,CASE WHEN v_phone IS NULL THEN v_name END,nullif(p->>'requested_on','')::date,
          jsonb_strip_nulls(jsonb_build_object('need',left(p->>'need',100),'barrier',left(p->>'barrier',100),
          'payment',left(p->>'payment',80),'capacity',left(p->>'capacity',50),'timing',left(p->>'timing',32),
          'source',left(p->>'source',100),'assignee',left(p->>'assignee',32))))
  RETURNING id INTO v_id;

  IF coalesce((p ->> 'sms_permission')::boolean, false) AND v_cust IS NOT NULL THEN
    IF app.current_seller_role() = 'owner' THEN
      BEGIN
        PERFORM public.set_channel_consent(v_cust, 'sms', true, format('اجازه شفاهی در استعلام %s', v_id));
        v_consent := 'confirmed';
      EXCEPTION WHEN sqlstate 'P0002' THEN v_consent := 'declined';     -- archived for marketing: never re-granted here
      END;
    ELSE
      v_consent := 'pending';
    END IF;
    UPDATE public.inquiries SET consent_request = v_consent WHERE seller_id = v_seller AND id = v_id;
  END IF;
  RETURN jsonb_build_object('inquiry_id', v_id, 'customer_id', v_cust, 'customer_created', v_created, 'consent', v_consent, 'in_stock', v_stock);
END
$function$;

DROP FUNCTION app.market_allowed(uuid);
DROP POLICY market_match_tenant ON public.market_sources;
REVOKE SELECT(seller_id,url,kind,matched_id,matched_at,matched_name,matched_sku) ON public.market_sources FROM app_definer;
ALTER TABLE public.market_sources DROP COLUMN matched_id,DROP COLUMN matched_at,DROP COLUMN matched_name,DROP COLUMN matched_sku;

ALTER TABLE public.service_journeys DROP COLUMN useful_at;
DROP FUNCTION app.inquiry_team();
DROP INDEX public.inquiry_by_invoice;
ALTER TABLE public.inquiries DROP COLUMN responsible_id;
DROP TRIGGER enforce_coach_capacity ON public.seller_members;
DROP FUNCTION app.manage_capacity(uuid,int),app.capacity_guard(),app.coach_sample(uuid,int,int,boolean),app.capacity_list(),app.pilot_evidence(uuid[],date);
DROP TABLE app.coach_limits,app.coach_samples;
