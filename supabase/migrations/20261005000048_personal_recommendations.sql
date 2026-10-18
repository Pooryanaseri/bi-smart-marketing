-- =============================================================================
-- 20261005000048_personal_recommendations
-- Personal product recommendations: basket rules only know "A with B in the same
-- order". Item-item similarity over each customer's whole history recommends,
-- per customer, products bought by similar buyers that this customer has not
-- bought yet - and says why (GR-09).
-- - product_similarity: cosine over customers (co-buyers / sqrt(buyers_a x
--   buyers_b)), valid completed invoices before the as-of day (GR-08), pairs
--   with >= 2 co-buyers.
-- - recommendation_evaluations: an honest offline test at each refresh: the
--   similarity is rebuilt from purchases before as_of - 60 days and its top 5
--   for each returning customer is checked against the new products they really
--   bought in the next 60 days, next to "the 5 best sellers they don't own".
--   validated = personal hit rate >= popularity hit rate on >= 20 customers.
-- - refresh_product_similarity(as_of): worker only (nightly affinity job).
-- - personal_recommendations(customer, as_of, limit): active products in stock,
--   not yet bought, with the reason and whether the method is validated.
-- Reversible.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.product_similarity (
  seller_id    uuid NOT NULL REFERENCES public.sellers (id),
  product_a    uuid NOT NULL,
  product_b    uuid NOT NULL,
  co_customers integer NOT NULL CHECK (co_customers >= 2),
  customers_a  integer NOT NULL CHECK (customers_a >= co_customers),
  customers_b  integer NOT NULL CHECK (customers_b >= co_customers),
  similarity   numeric(7,6) NOT NULL CHECK (similarity > 0 AND similarity <= 1),
  as_of        date NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, product_a, product_b),
  CHECK (product_a <> product_b),
  FOREIGN KEY (seller_id, product_a) REFERENCES public.products (seller_id, id),
  FOREIGN KEY (seller_id, product_b) REFERENCES public.products (seller_id, id)
);
CREATE INDEX idx_product_similarity_b ON public.product_similarity (seller_id, product_b);
CREATE INDEX idx_product_similarity_seller_as_of ON public.product_similarity (seller_id, as_of);

CREATE TABLE public.recommendation_evaluations (
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  as_of      date NOT NULL,
  metrics    jsonb NOT NULL,
  validated  boolean NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, as_of)
);
CREATE INDEX idx_recommendation_evaluations_created ON public.recommendation_evaluations (seller_id, created_at DESC);

ALTER TABLE public.product_similarity ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.recommendation_evaluations ENABLE ROW LEVEL SECURITY;
CREATE POLICY product_similarity_tenant_select ON public.product_similarity FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY recommendation_evaluations_tenant_select ON public.recommendation_evaluations FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_similarity_definer_tenant ON public.product_similarity FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY recommendation_evaluations_definer_tenant ON public.recommendation_evaluations FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER product_similarity_enforce_seller_id BEFORE INSERT OR UPDATE ON public.product_similarity FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER recommendation_evaluations_enforce_seller_id BEFORE INSERT OR UPDATE ON public.recommendation_evaluations FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.product_similarity, public.recommendation_evaluations FROM anon, authenticated;
GRANT SELECT ON public.product_similarity, public.recommendation_evaluations TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_similarity, public.recommendation_evaluations TO app_definer;

/** Distinct (customer, product) purchases of a seller before a time (valid completed invoices). */
CREATE FUNCTION app.customer_products(p_seller uuid, p_before timestamptz)
RETURNS TABLE (customer_id uuid, product_id uuid)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT DISTINCT i.customer_id, it.product_id
  FROM public.v_valid_invoices i
  JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
  WHERE i.seller_id = p_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < p_before
$$;

/** Cosine similarity between products over their buyers, pairs with >= 2 co-buyers (both directions). */
CREATE FUNCTION app.product_similarity_at(p_seller uuid, p_before timestamptz)
RETURNS TABLE (product_a uuid, product_b uuid, co_customers integer, customers_a integer, customers_b integer, similarity numeric)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH cp AS (SELECT * FROM app.customer_products(p_seller, p_before)),
  n AS (SELECT product_id, count(*)::integer AS n FROM cp GROUP BY 1),
  co AS (
    SELECT x.product_id AS a, y.product_id AS b, count(*)::integer AS co
    FROM cp x JOIN cp y ON y.customer_id = x.customer_id AND y.product_id <> x.product_id
    GROUP BY 1, 2
  )
  SELECT co.a, co.b, co.co, na.n, nb.n, round(co.co / sqrt(na.n::numeric * nb.n), 6)
  FROM co JOIN n na ON na.product_id = co.a JOIN n nb ON nb.product_id = co.b
  WHERE co.co >= 2
$$;

/** Nightly (worker): rebuild the similarity at as_of and record an honest offline evaluation. */
CREATE FUNCTION public.refresh_product_similarity(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of - 60);
  v_end    timestamptz := app.day_start(p_as_of);
  v_pairs  integer;
  v_m      jsonb;
BEGIN
  DELETE FROM public.product_similarity WHERE seller_id = v_seller;
  INSERT INTO public.product_similarity (seller_id, product_a, product_b, co_customers, customers_a, customers_b, similarity, as_of)
  SELECT v_seller, s.product_a, s.product_b, s.co_customers, s.customers_a, s.customers_b, s.similarity, p_as_of
  FROM app.product_similarity_at(v_seller, v_end) s;
  GET DIAGNOSTICS v_pairs = ROW_COUNT;

  -- offline test: learn before the cutoff, check the new products bought in the 60 days after it
  WITH past AS (SELECT * FROM app.customer_products(v_seller, v_cut)),
  sim AS (SELECT * FROM app.product_similarity_at(v_seller, v_cut)),
  fut AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= v_cut AND i.purchased_at < v_end
  ),
  newbuy AS (   -- returning customers and the products new to them
    SELECT f.customer_id, f.product_id FROM fut f
    WHERE EXISTS (SELECT 1 FROM past p WHERE p.customer_id = f.customer_id)
      AND NOT EXISTS (SELECT 1 FROM past p WHERE p.customer_id = f.customer_id AND p.product_id = f.product_id)
  ),
  testc AS (SELECT DISTINCT customer_id FROM newbuy),
  pers AS (
    SELECT customer_id, product_id FROM (
      SELECT t.customer_id, s.product_b AS product_id, sum(s.similarity) AS score,
             row_number() OVER (PARTITION BY t.customer_id ORDER BY sum(s.similarity) DESC, s.product_b) AS rk
      FROM testc t JOIN past p ON p.customer_id = t.customer_id JOIN sim s ON s.product_a = p.product_id
      WHERE NOT EXISTS (SELECT 1 FROM past q WHERE q.customer_id = t.customer_id AND q.product_id = s.product_b)
      GROUP BY t.customer_id, s.product_b) z WHERE rk <= 5
  ),
  pop AS (SELECT product_id, count(*) AS n FROM past GROUP BY 1),
  popk AS (
    SELECT customer_id, product_id FROM (
      SELECT t.customer_id, pp.product_id, row_number() OVER (PARTITION BY t.customer_id ORDER BY pp.n DESC, pp.product_id) AS rk
      FROM testc t CROSS JOIN pop pp
      WHERE NOT EXISTS (SELECT 1 FROM past q WHERE q.customer_id = t.customer_id AND q.product_id = pp.product_id)) z WHERE rk <= 5
  ),
  hits AS (
    SELECT t.customer_id,
           EXISTS (SELECT 1 FROM pers x JOIN newbuy nb ON nb.customer_id = x.customer_id AND nb.product_id = x.product_id WHERE x.customer_id = t.customer_id) AS hp,
           EXISTS (SELECT 1 FROM popk x JOIN newbuy nb ON nb.customer_id = x.customer_id AND nb.product_id = x.product_id WHERE x.customer_id = t.customer_id) AS hq,
           EXISTS (SELECT 1 FROM pers x WHERE x.customer_id = t.customer_id) AS covered
    FROM testc t
  )
  SELECT jsonb_build_object(
    'test_customers', count(*), 'covered', count(*) FILTER (WHERE covered),
    'hit_rate_personal', round(avg(hp::integer), 4), 'hit_rate_popularity', round(avg(hq::integer), 4),
    'k', 5, 'learn_before', v_cut, 'test_until', v_end,
    'method', 'top 5 by Σ cosine similarity to the customer''s products vs top 5 best sellers the customer does not own; hit = bought one of them in the next 60 days')
  INTO v_m FROM hits;

  INSERT INTO public.recommendation_evaluations (seller_id, as_of, metrics, validated)
  VALUES (v_seller, p_as_of, v_m || jsonb_build_object('pairs', v_pairs),
          coalesce((v_m ->> 'test_customers')::integer >= 20
                   AND (v_m ->> 'hit_rate_personal')::numeric >= (v_m ->> 'hit_rate_popularity')::numeric, false))
  ON CONFLICT (seller_id, as_of) DO UPDATE SET metrics = EXCLUDED.metrics, validated = EXCLUDED.validated, created_at = now();
  RETURN v_m || jsonb_build_object('pairs', v_pairs);
END
$$;

/** Up to p_limit products for a customer: similar to what they bought, not bought yet, active and in stock. */
CREATE FUNCTION public.personal_recommendations(p_customer uuid, p_as_of date, p_limit integer DEFAULT 5)
RETURNS TABLE (product_id uuid, sku text, product_name text, score numeric, because_product text, co_customers integer,
               similarity numeric, on_hand integer, validated boolean)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH me AS (SELECT * FROM app.customer_products(app.require_seller(), app.day_start(p_as_of)) WHERE customer_id = p_customer),
  cand AS (
    SELECT s.product_b, sum(s.similarity) AS score,
           (array_agg(s.product_a ORDER BY s.similarity DESC))[1] AS because,
           (array_agg(s.co_customers ORDER BY s.similarity DESC))[1] AS co,
           max(s.similarity) AS top_sim
    FROM me JOIN public.product_similarity s ON s.product_a = me.product_id
    WHERE NOT EXISTS (SELECT 1 FROM me m2 WHERE m2.product_id = s.product_b)
    GROUP BY s.product_b
  ),
  stock AS (SELECT ii.product_id, ii.on_hand FROM public.inventory_intelligence(p_as_of) ii)
  SELECT c.product_b, p.sku, p.name, round(c.score, 4), pa.name, c.co, c.top_sim, st.on_hand,
         coalesce((SELECT e.validated FROM public.recommendation_evaluations e ORDER BY e.as_of DESC LIMIT 1), false)
  FROM cand c
  JOIN public.products p ON p.id = c.product_b AND p.is_active
  JOIN public.products pa ON pa.id = c.because
  JOIN stock st ON st.product_id = c.product_b AND st.on_hand > 0
  ORDER BY c.score DESC, p.sku
  LIMIT greatest(1, least(p_limit, 20))
$$;

REVOKE ALL ON FUNCTION app.customer_products(uuid, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.product_similarity_at(uuid, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.customer_products(uuid, timestamptz), app.product_similarity_at(uuid, timestamptz) TO app_definer, authenticated;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.refresh_product_similarity(date) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.refresh_product_similarity(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.refresh_product_similarity(date) TO app_worker;
REVOKE ALL ON FUNCTION public.personal_recommendations(uuid, date, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.personal_recommendations(uuid, date, integer) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.personal_recommendations(uuid, date, integer);
DROP FUNCTION IF EXISTS public.refresh_product_similarity(date);
DROP FUNCTION IF EXISTS app.product_similarity_at(uuid, timestamptz);
DROP FUNCTION IF EXISTS app.customer_products(uuid, timestamptz);
DROP TABLE IF EXISTS public.recommendation_evaluations;
DROP TABLE IF EXISTS public.product_similarity;
