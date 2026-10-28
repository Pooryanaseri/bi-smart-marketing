-- =============================================================================
-- 20261005000148_tourist_mode
-- «فصل گردشگری»: what tourists buy, what they buy together, and price tags
-- they can read.
-- - app.jalali_month(date): the Jalali month from fixed Gregorian start days
--   (like app.persian_season; at most a day off around a month's start).
-- - products.name_en / name_ar: the product's name for price tags in English
--   and Arabic (optional; the owner or staff type it).
-- - public.tourist_favorites(as_of, days): products ranked by what tourists
--   bought — customers classified «tourist» (0142) when there are 5 or more of
--   them in the window, otherwise every sale in the store's tourist months
--   (analytics_settings.tourist_peak_months, 0144, plus the Nowruz holidays)
--   against the other months (lift). Valid invoices only (GR-08); with units,
--   buyers, profit per unit and stock, and which basis was used (GR-09).
-- - public.tourist_pairs(as_of, days): two products bought on the same
--   invoice by the same population, 2+ times, both active and sold above cost:
--   a «souvenir set» to put side by side (no discount is suggested).
-- Down: drops the functions and the columns (the translations are lost).
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION app.jalali_month(p_day date)
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN to_char(p_day, 'MM-DD') BETWEEN '03-21' AND '04-20' THEN 1
    WHEN to_char(p_day, 'MM-DD') BETWEEN '04-21' AND '05-21' THEN 2
    WHEN to_char(p_day, 'MM-DD') BETWEEN '05-22' AND '06-21' THEN 3
    WHEN to_char(p_day, 'MM-DD') BETWEEN '06-22' AND '07-22' THEN 4
    WHEN to_char(p_day, 'MM-DD') BETWEEN '07-23' AND '08-22' THEN 5
    WHEN to_char(p_day, 'MM-DD') BETWEEN '08-23' AND '09-22' THEN 6
    WHEN to_char(p_day, 'MM-DD') BETWEEN '09-23' AND '10-22' THEN 7
    WHEN to_char(p_day, 'MM-DD') BETWEEN '10-23' AND '11-21' THEN 8
    WHEN to_char(p_day, 'MM-DD') BETWEEN '11-22' AND '12-21' THEN 9
    WHEN to_char(p_day, 'MM-DD') >= '12-22' OR to_char(p_day, 'MM-DD') <= '01-20' THEN 10
    WHEN to_char(p_day, 'MM-DD') BETWEEN '01-21' AND '02-19' THEN 11
    ELSE 12 END
$function$;

ALTER TABLE public.products
  ADD COLUMN name_en text CONSTRAINT products_name_en_check CHECK (char_length(name_en) BETWEEN 1 AND 120),
  ADD COLUMN name_ar text CONSTRAINT products_name_ar_check CHECK (char_length(name_ar) BETWEEN 1 AND 120);
GRANT UPDATE (name_en, name_ar) ON public.products TO authenticated;   -- members update named columns only (RLS: own store)

-- the sales of a population: tourists (by customer) or, without enough of them, the tourist months
CREATE OR REPLACE FUNCTION app.tourist_sales(p_as_of date, p_days integer)
 RETURNS TABLE(invoice_id uuid, customer_id uuid, product_id uuid, quantity numeric, in_season boolean, basis text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(a.tourist_peak_months, '{10,11}') AS months
      FROM (SELECT app.current_seller_id() AS sid) s LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
  ), lines AS (
    SELECT i.id AS invoice_id, i.customer_id, it.product_id, it.quantity::numeric AS quantity,
           (app.jalali_month((i.purchased_at AT TIME ZONE app.business_tz())::date) = ANY ((SELECT months FROM cfg)::integer[])
            OR to_char((i.purchased_at AT TIME ZONE app.business_tz())::date, 'MM-DD') BETWEEN '03-21' AND '04-02') AS in_season,
           ms.market_segment = 'tourist' AS tourist
      FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
      LEFT JOIN public.customer_market_segments ms ON ms.seller_id = i.seller_id AND ms.customer_id = i.customer_id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - make_interval(days => p_days)
       AND i.purchased_at < app.day_start(p_as_of + 1)
  ), enough AS (SELECT count(DISTINCT customer_id) FILTER (WHERE tourist) >= 5 AS ok FROM lines)
  SELECT l.invoice_id, l.customer_id, l.product_id, l.quantity, l.in_season,
         CASE WHEN (SELECT ok FROM enough) THEN 'tourist_customers' ELSE 'tourist_months' END
    FROM lines l
   WHERE CASE WHEN (SELECT ok FROM enough) THEN l.tourist ELSE true END
$function$;

CREATE OR REPLACE FUNCTION public.tourist_favorites(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(product_id uuid, name text, name_en text, name_ar text, sku text, price numeric, unit_profit numeric, on_hand integer,
               units numeric, buyers integer, lift numeric, basis text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (SELECT * FROM app.tourist_sales(p_as_of, least(greatest(coalesce(p_days, 365), 30), 730))),
  b AS (SELECT max(basis) AS basis FROM s),
  days AS (     -- for the months basis: units per season day against units per other day
    SELECT count(DISTINCT d) FILTER (WHERE app.jalali_month(d) = ANY (coalesce((SELECT a.tourist_peak_months FROM public.analytics_settings a LIMIT 1), '{10,11}')::integer[])
                                     OR to_char(d, 'MM-DD') BETWEEN '03-21' AND '04-02') AS season_days,
           count(DISTINCT d) AS all_days
      FROM (SELECT g::date AS d FROM generate_series(p_as_of - least(greatest(coalesce(p_days, 365), 30), 730), p_as_of, interval '1 day') g) z
  ), per AS (
    SELECT s.product_id,
           sum(s.quantity) FILTER (WHERE (SELECT basis FROM b) = 'tourist_customers' OR s.in_season) AS units,
           count(DISTINCT s.customer_id) FILTER (WHERE (SELECT basis FROM b) = 'tourist_customers' OR s.in_season) AS buyers,
           sum(s.quantity) FILTER (WHERE s.in_season) AS season_units, sum(s.quantity) FILTER (WHERE NOT s.in_season) AS other_units
      FROM s GROUP BY s.product_id
  )
  SELECT p.id, p.name, p.name_en, p.name_ar, p.sku, p.sale_price, p.sale_price - p.cost_price,
         (SELECT sum(e.quantity)::integer FROM public.inventory_events e WHERE e.seller_id = p.seller_id AND e.product_id = p.id),
         per.units, per.buyers::integer,
         CASE WHEN (SELECT basis FROM b) = 'tourist_months' AND d.season_days > 0 AND d.all_days > d.season_days AND coalesce(per.other_units, 0) > 0
              THEN round((per.season_units / d.season_days) / (per.other_units / (d.all_days - d.season_days)), 2) END,
         (SELECT basis FROM b)
    FROM per JOIN public.products p ON p.id = per.product_id CROSS JOIN days d
   WHERE p.is_active AND per.units > 0
     AND ((SELECT basis FROM b) = 'tourist_customers' OR coalesce(per.other_units, 0) = 0
          OR (per.season_units / nullif(d.season_days, 0)) > (per.other_units / nullif(d.all_days - d.season_days, 0)))
   ORDER BY per.units DESC, p.sku
   LIMIT 20
$function$;
REVOKE ALL ON FUNCTION public.tourist_favorites(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tourist_favorites(date, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.tourist_pairs(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(a_id uuid, a_name text, b_id uuid, b_name text, together integer, price numeric, unit_profit numeric, basis text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (SELECT * FROM app.tourist_sales(p_as_of, least(greatest(coalesce(p_days, 365), 30), 730))
              WHERE basis = 'tourist_customers' OR in_season),
  inv AS (SELECT DISTINCT invoice_id, product_id FROM s)
  SELECT pa.id, pa.name, pb.id, pb.name, count(*)::integer, pa.sale_price + pb.sale_price,
         (pa.sale_price - pa.cost_price) + (pb.sale_price - pb.cost_price), (SELECT max(basis) FROM s)
    FROM inv x JOIN inv y ON y.invoice_id = x.invoice_id AND y.product_id > x.product_id
    JOIN public.products pa ON pa.id = x.product_id JOIN public.products pb ON pb.id = y.product_id
   WHERE pa.is_active AND pb.is_active AND pa.sale_price > pa.cost_price AND pb.sale_price > pb.cost_price
   GROUP BY pa.id, pa.name, pb.id, pb.name, pa.sale_price, pb.sale_price, pa.cost_price, pb.cost_price
  HAVING count(*) >= 2
   ORDER BY count(*) DESC, 7 DESC
   LIMIT 10
$function$;
REVOKE ALL ON FUNCTION public.tourist_pairs(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.tourist_pairs(date, integer) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.tourist_pairs(date, integer);
DROP FUNCTION IF EXISTS public.tourist_favorites(date, integer);
DROP FUNCTION IF EXISTS app.tourist_sales(date, integer);
REVOKE UPDATE (name_en, name_ar) ON public.products FROM authenticated;
ALTER TABLE public.products DROP COLUMN IF EXISTS name_ar, DROP COLUMN IF EXISTS name_en;
DROP FUNCTION IF EXISTS app.jalali_month(date);
