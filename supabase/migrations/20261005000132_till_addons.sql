-- =============================================================================
-- 20261005000132_till_addons
-- «سؤال طلایی صندوق»: at the till, the one item people who buy this usually
-- also take, with what it leaves; one tap adds it to the sale.
-- - public.till_addon_rules(): per product in the latest basket analysis, the
--   co-purchased product with the highest expected profit (confidence x unit
--   margin), only rules that passed the minimum sample (the analysis' own
--   n_min), with lift > 1 and confidence >= 0.2, the add-on active, sold above
--   its cost, and not out of stock where stock is tracked. Evidence: the share
--   of buyers, the sample, the margin (GR-09). No discount is suggested.
-- - till_addons + public.record_till_addons(invoice, shown): which add-ons were
--   shown during a sale; «accepted» is read from the invoice itself (the item
--   is on it), not from the client. One row per invoice and add-on.
-- - public.till_addon_results(days): shown, accepted, and the net profit of the
--   accepted lines (valid invoices only, GR-08).
-- Down: refused while rows exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.till_addons (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id             uuid NOT NULL REFERENCES public.sellers (id),
  invoice_id            uuid NOT NULL,
  antecedent_product_id uuid NOT NULL,
  product_id            uuid NOT NULL,
  accepted              boolean NOT NULL,
  created_at            timestamptz NOT NULL DEFAULT now(),
  idempotency_key       text NOT NULL,
  CONSTRAINT till_addons_invoice_fk FOREIGN KEY (seller_id, invoice_id) REFERENCES public.invoices (seller_id, id),
  CONSTRAINT till_addons_antecedent_fk FOREIGN KEY (seller_id, antecedent_product_id) REFERENCES public.products (seller_id, id),
  CONSTRAINT till_addons_product_fk FOREIGN KEY (seller_id, product_id) REFERENCES public.products (seller_id, id),
  CONSTRAINT till_addons_idempotency UNIQUE (seller_id, idempotency_key)
);
COMMENT ON TABLE public.till_addons IS 'add-ons suggested at the till and whether the sale took them (0132)';
CREATE INDEX idx_till_addons_seller_created ON public.till_addons (seller_id, created_at);
CREATE INDEX idx_till_addons_seller_invoice ON public.till_addons (seller_id, invoice_id);
ALTER TABLE public.till_addons ENABLE ROW LEVEL SECURITY;
CREATE POLICY till_addons_tenant_select ON public.till_addons FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY till_addons_definer_tenant ON public.till_addons FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.till_addons FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.till_addons TO authenticated;
GRANT SELECT, INSERT ON public.till_addons TO app_definer;
CREATE TRIGGER till_addons_enforce_seller_id BEFORE INSERT OR UPDATE ON public.till_addons
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

CREATE OR REPLACE FUNCTION public.till_addon_rules()
 RETURNS TABLE(antecedent_id uuid, product_id uuid, name text, price numeric, confidence numeric, sample_size integer, unit_profit numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT DISTINCT ON (r.antecedent_product_id) r.antecedent_product_id, p.id, p.name, p.sale_price, round(r.confidence, 3), r.sample_size,
         p.sale_price - p.cost_price
  FROM public.product_affinity_rules r
  JOIN public.products p ON p.seller_id = r.seller_id AND p.id = r.consequent_product_id
  WHERE r.as_of = (SELECT max(x.as_of) FROM public.product_affinity_rules x WHERE x.seller_id = r.seller_id)
    AND r.lift > 1 AND r.confidence >= 0.2 AND p.is_active AND p.sale_price > p.cost_price
    AND coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = p.seller_id AND e.product_id = p.id), 1) > 0
  ORDER BY r.antecedent_product_id, r.confidence * (p.sale_price - p.cost_price) DESC, p.id
$function$;
REVOKE ALL ON FUNCTION public.till_addon_rules() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_addon_rules() TO authenticated;

-- p_shown: [{"antecedent": uuid, "product": uuid}, ...] as the till showed them; accepted = the item is on the invoice
CREATE OR REPLACE FUNCTION public.record_till_addons(p_invoice uuid, p_shown jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); n integer;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND id = p_invoice) THEN
    RAISE EXCEPTION 'invoice not found' USING ERRCODE = 'P0002';
  END IF;
  IF jsonb_typeof(coalesce(p_shown, '[]')) <> 'array' OR jsonb_array_length(coalesce(p_shown, '[]')) > 20 THEN
    RAISE EXCEPTION 'invalid list' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.till_addons (seller_id, invoice_id, antecedent_product_id, product_id, accepted, idempotency_key)
  SELECT v_seller, p_invoice, a.id, b.id,
         EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = p_invoice AND it.product_id = b.id),
         'addon:' || p_invoice || ':' || b.id
    FROM jsonb_array_elements(coalesce(p_shown, '[]')) x
    JOIN public.products a ON a.seller_id = v_seller AND a.id::text = x ->> 'antecedent'
    JOIN public.products b ON b.seller_id = v_seller AND b.id::text = x ->> 'product'
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$function$;
ALTER FUNCTION public.record_till_addons(uuid, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.record_till_addons(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_till_addons(uuid, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.till_addon_results(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH t AS (
    SELECT a.* FROM public.till_addons a
    JOIN public.v_valid_invoices i ON i.seller_id = a.seller_id AND i.id = a.invoice_id
    WHERE a.created_at >= now() - make_interval(days => p_days)
  )
  SELECT jsonb_build_object('days', p_days, 'shown', (SELECT count(*) FROM t),
    'accepted', (SELECT count(*) FROM t WHERE accepted),
    'net_profit', (SELECT coalesce(sum(it.net_profit), 0) FROM t JOIN public.invoice_items it
                     ON it.seller_id = t.seller_id AND it.invoice_id = t.invoice_id AND it.product_id = t.product_id WHERE t.accepted))
$function$;
REVOKE ALL ON FUNCTION public.till_addon_results(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.till_addon_results(integer) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.till_addons) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'till add-on records exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.till_addon_results(integer);
DROP FUNCTION IF EXISTS public.record_till_addons(uuid, jsonb);
DROP FUNCTION IF EXISTS public.till_addon_rules();
DROP TABLE IF EXISTS public.till_addons;
