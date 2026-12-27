-- +migrate Up
CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS MATERIALIZED (SELECT app.growth_model(p_as_of) m)
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm_fast(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN cfg
  WHERE m->>'mode' NOT IN ('project','once')
    AND (m->>'mode'<>'rare' OR r.recency_days >= (m->>'cycle')::integer)
    AND r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.consent_sms AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS MATERIALIZED (SELECT app.growth_model(p_as_of) m)
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm_fast(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN cfg
  WHERE m->>'mode' NOT IN ('project','once')
    AND (m->>'mode'<>'rare' OR r.recency_days >= (m->>'cycle')::integer)
    AND r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;
