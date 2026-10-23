-- =============================================================================
-- 20261005000096_identified_customers
-- An invoice without a customer counts in sales but feeds nothing else: no
-- RFM, no campaign, no loyalty, no repeat-purchase reminder. In a walk-in or
-- Instagram store the customer's phone is often simply not asked for; that
-- share was invisible.
-- - invoices.recorded_by: who recorded the invoice (the claim's user: the
--   owner, a staff member, or a job such as the shop webhook or an import
--   run by the worker). Set by default from the claims; NULL for the history.
-- - public.identified_customer_rate(as_of): the share of valid invoices (GR-08)
--   with a customer, by 30-day period (6 of them) and, for the last 90 days, by who
--   recorded them, with the sales of the unidentified ones (what the store's
--   marketing cannot reach). Evidence for every number (GR-09).
-- Down: the column and the function are dropped (who recorded which invoice
-- from now on is lost; nothing else depends on it).
-- =============================================================================

-- +migrate Up

-- no rewrite: existing rows stay NULL ("not known"), new rows take the claim's user
ALTER TABLE public.invoices ADD COLUMN recorded_by uuid;
ALTER TABLE public.invoices ALTER COLUMN recorded_by SET DEFAULT app.current_user_id();
COMMENT ON COLUMN public.invoices.recorded_by IS 'the user (or job) whose claims recorded the invoice (0096); NULL before 0096';

CREATE OR REPLACE FUNCTION public.identified_customer_rate(p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH v AS (
    SELECT i.customer_id IS NOT NULL AS known, i.total_amount, r.recorded_by,
           -- 30-day periods ending at as_of (0 = the latest)
           (p_as_of - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30 AS period,
           i.purchased_at >= (p_as_of - 89)::timestamptz AS recent
    FROM public.v_valid_invoices i
    JOIN public.invoices r ON r.seller_id = i.seller_id AND r.id = i.id     -- the view predates recorded_by
    WHERE i.purchased_at < (p_as_of + 1)::timestamptz
      AND i.purchased_at >= (p_as_of - 179)::timestamptz
  ), who AS (
    SELECT v.*, CASE
        WHEN v.recorded_by IS NULL THEN 'unknown'
        WHEN m.role IS NOT NULL THEN m.role
        WHEN v.recorded_by::text LIKE '00000000-0000-0000-0000-%' THEN 'automatic'
        ELSE 'former_member' END AS kind,
      m.created_at AS member_since
    FROM v LEFT JOIN public.seller_members m ON m.user_id = v.recorded_by AND m.seller_id = (SELECT app.current_seller_id())
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of,
    'recent', (SELECT jsonb_build_object('invoices', count(*), 'identified', count(*) FILTER (WHERE known),
                 'rate', round(count(*) FILTER (WHERE known)::numeric / nullif(count(*), 0), 3),
                 'unidentified_sales', coalesce(sum(total_amount) FILTER (WHERE NOT known), 0))
               FROM v WHERE recent),
    'by_period', (SELECT coalesce(jsonb_agg(jsonb_build_object('period_end', p_as_of - 30 * period, 'invoices', n, 'identified', k,
                   'rate', round(k::numeric / nullif(n, 0), 3)) ORDER BY period DESC), '[]'::jsonb)
                 FROM (SELECT period, count(*) AS n, count(*) FILTER (WHERE known) AS k FROM v GROUP BY period) x),
    'by_recorder', (SELECT coalesce(jsonb_agg(jsonb_build_object('kind', kind, 'user_id', recorded_by, 'invoices', n, 'identified', k,
                      'rate', round(k::numeric / nullif(n, 0), 3)) ORDER BY n DESC), '[]'::jsonb)
                    FROM (SELECT kind, recorded_by, count(*) AS n, count(*) FILTER (WHERE known) AS k
                          FROM who WHERE recent GROUP BY kind, recorded_by) y))
$function$;
COMMENT ON FUNCTION public.identified_customer_rate(date) IS 'share of valid invoices with a customer, by 30-day period and by who recorded them (0096)';
REVOKE ALL ON FUNCTION public.identified_customer_rate(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.identified_customer_rate(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.identified_customer_rate(date);
ALTER TABLE public.invoices DROP COLUMN IF EXISTS recorded_by;
