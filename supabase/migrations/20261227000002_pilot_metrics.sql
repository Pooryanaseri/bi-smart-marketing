-- +migrate Up
CREATE INDEX kimia_support_period ON app.kimia_store_visits(seller,entered_at) WHERE kind='support';
CREATE OR REPLACE FUNCTION public.operator_stores(p_query text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_q text := nullif(btrim(coalesce(p_query, '')), ''); v_phone text := app.normalize_phone(nullif(btrim(coalesce(p_query, '')), ''));
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
    SELECT s.id, EXISTS (SELECT FROM public.seller_members m WHERE m.seller_id=s.id AND m.user_id=app.current_user_id()
       AND m.role='owner' AND m.status='active') AS own_store, (SELECT term_months FROM public.subscriptions WHERE seller_id=s.id) AS term_months, s.name, s.industry, s.city,
           (SELECT jsonb_object_agg(k,jsonb_build_object('starts',starts,'renewals',renewals)) FROM (
              SELECT to_char(lower(t.term) AT TIME ZONE app.business_tz(),'YYYY-MM') k,
                count(*) starts,count(*) FILTER(WHERE t.pos>1) renewals
              FROM public.subscriptions sub CROSS JOIN LATERAL unnest(sub.term_periods) WITH ORDINALITY t(term,pos)
              WHERE sub.seller_id=s.id AND lower(t.term)<=now() GROUP BY 1
           ) terms) AS service_terms,
           (SELECT jsonb_object_agg(k,minutes) FROM (
              SELECT to_char(m.dt,'YYYY-MM') k,
                round(sum(extract(epoch from least(v.ended_at,(m.dt+interval '1 month') AT TIME ZONE app.business_tz())-
                  greatest(v.entered_at,m.dt AT TIME ZONE app.business_tz())))/60)::int minutes
              FROM app.kimia_store_visits v CROSS JOIN LATERAL generate_series(
                date_trunc('month',v.entered_at AT TIME ZONE app.business_tz()),
                date_trunc('month',(v.ended_at-interval '1 microsecond') AT TIME ZONE app.business_tz()),interval '1 month') m(dt)
              WHERE v.seller=s.id AND v.kind='support' AND v.ended_at>v.entered_at GROUP BY 1
           ) hours) AS service_minutes, s.status, s.created_at, s.is_demo,
           app.subscription_state(s.id) ->> 'state' AS state, app.subscription_state(s.id) ->> 'ends_at' AS ends_at,
           (SELECT c.billing FROM public.operator_store_creations c WHERE c.seller_id = s.id LIMIT 1) AS made_by_operator,
           (SELECT jsonb_agg(jsonb_build_object('phone', u.phone, 'email', u.email)) FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
             WHERE m.seller_id = s.id AND m.role = 'owner' AND m.status = 'active') AS owners,
           (SELECT jsonb_build_object('phone', u.phone, 'name', m.display_name, 'enters_data', m.support_data) FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
             WHERE m.seller_id = s.id AND m.role = 'support' AND m.status = 'active' LIMIT 1) AS support,
           (SELECT count(*) FROM public.seller_members m WHERE m.seller_id = s.id AND m.status = 'active') AS members,
           (SELECT count(*) FROM public.invoices i WHERE i.seller_id = s.id AND i.purchased_at > now() - interval '30 days') AS invoices_30d,
           (SELECT max(i.purchased_at) FROM public.invoices i WHERE i.seller_id = s.id) AS last_invoice
      FROM public.sellers s
     WHERE v_q IS NULL OR s.name ILIKE '%' || v_q || '%'
        OR EXISTS (SELECT 1 FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
                    WHERE m.seller_id = s.id AND m.status = 'active' AND (u.phone = v_phone OR u.email = lower(v_q)))
     ORDER BY s.created_at DESC LIMIT 200) x);
END
$function$;

-- +migrate Down
DROP INDEX app.kimia_support_period;
CREATE OR REPLACE FUNCTION public.operator_stores(p_query text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_q text := nullif(btrim(coalesce(p_query, '')), ''); v_phone text := app.normalize_phone(nullif(btrim(coalesce(p_query, '')), ''));
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
    SELECT s.id, EXISTS (SELECT FROM public.seller_members m WHERE m.seller_id=s.id AND m.user_id=app.current_user_id()
       AND m.role='owner' AND m.status='active') AS own_store, (SELECT term_months FROM public.subscriptions WHERE seller_id=s.id) AS term_months, s.name, s.industry, s.city, s.status, s.created_at, s.is_demo,
           app.subscription_state(s.id) ->> 'state' AS state, app.subscription_state(s.id) ->> 'ends_at' AS ends_at,
           (SELECT c.billing FROM public.operator_store_creations c WHERE c.seller_id = s.id LIMIT 1) AS made_by_operator,
           (SELECT jsonb_agg(jsonb_build_object('phone', u.phone, 'email', u.email)) FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
             WHERE m.seller_id = s.id AND m.role = 'owner' AND m.status = 'active') AS owners,
           (SELECT jsonb_build_object('phone', u.phone, 'name', m.display_name, 'enters_data', m.support_data) FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
             WHERE m.seller_id = s.id AND m.role = 'support' AND m.status = 'active' LIMIT 1) AS support,
           (SELECT count(*) FROM public.seller_members m WHERE m.seller_id = s.id AND m.status = 'active') AS members,
           (SELECT count(*) FROM public.invoices i WHERE i.seller_id = s.id AND i.purchased_at > now() - interval '30 days') AS invoices_30d,
           (SELECT max(i.purchased_at) FROM public.invoices i WHERE i.seller_id = s.id) AS last_invoice
      FROM public.sellers s
     WHERE v_q IS NULL OR s.name ILIKE '%' || v_q || '%'
        OR EXISTS (SELECT 1 FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
                    WHERE m.seller_id = s.id AND m.status = 'active' AND (u.phone = v_phone OR u.email = lower(v_q)))
     ORDER BY s.created_at DESC LIMIT 200) x);
END
$function$;
