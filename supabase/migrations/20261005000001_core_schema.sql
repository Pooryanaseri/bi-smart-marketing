-- =============================================================================
-- 20261005000001_core_schema
-- Core multi-tenant schema: sellers, catalog, customers, invoices, inventory.
--
-- Tenant isolation (GR-03):
--   * every tenant table has seller_id NOT NULL + RLS + 4 per-command policies
--   * the tenant is ALWAYS taken from JWT claims via app.current_seller_id();
--     a BEFORE trigger overwrites any client-supplied seller_id on INSERT and
--     makes seller_id immutable on UPDATE
--   * composite FKs (seller_id, <parent>_id) make cross-tenant references
--     impossible even for privileged writers
-- Valid-invoice predicate lives in SQL (GR-08): view v_valid_invoices.
-- Reversible (GR-10): see the Down section.
-- =============================================================================

-- +migrate Up

-- gen_random_uuid() is built into PostgreSQL 13+; no extension needed.

-- ---------------------------------------------------------------------------
-- app schema: tenant helpers (not exposed as API tables)
-- ---------------------------------------------------------------------------
CREATE SCHEMA app;
GRANT USAGE ON SCHEMA app TO authenticated;

-- Tenant of the current request. Reads ONLY the server-signed JWT claim
-- "seller_id" (set by an auth hook — never from user_metadata/client input).
-- NULL when there is no claim -> every tenant policy evaluates to false.
CREATE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(auth.jwt() ->> 'seller_id', '')::uuid
$$;
REVOKE ALL ON FUNCTION app.current_seller_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.current_seller_id() TO authenticated;

-- INSERT: if a tenant claim exists, it wins over whatever the client sent.
-- UPDATE: seller_id can never change.
CREATE FUNCTION app.enforce_seller_id() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  claim uuid := app.current_seller_id();
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF claim IS NOT NULL THEN
      NEW.seller_id := claim;
    END IF;
    IF NEW.seller_id IS NULL THEN
      RAISE EXCEPTION 'seller_id could not be resolved from JWT claims'
        USING ERRCODE = '42501';
    END IF;
  ELSIF TG_OP = 'UPDATE' AND NEW.seller_id IS DISTINCT FROM OLD.seller_id THEN
    RAISE EXCEPTION 'seller_id is immutable' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.enforce_seller_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.enforce_seller_id() TO authenticated;

CREATE FUNCTION app.touch_updated_at() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.touch_updated_at() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.touch_updated_at() TO authenticated;

-- ---------------------------------------------------------------------------
-- sellers (tenant root)
-- ---------------------------------------------------------------------------
CREATE TABLE public.sellers (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name       text NOT NULL CHECK (length(btrim(name)) > 0),
  status     text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended', 'closed')),
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.sellers ENABLE ROW LEVEL SECURITY;
-- A tenant can read only its own seller row; sellers are managed by the platform.
CREATE POLICY sellers_select_own ON public.sellers FOR SELECT TO authenticated
  USING (id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.sellers FROM anon;
GRANT SELECT ON public.sellers TO authenticated;

-- ---------------------------------------------------------------------------
-- product_categories (hierarchical)
-- ---------------------------------------------------------------------------
CREATE TABLE public.product_categories (
  id         uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  name       text NOT NULL CHECK (length(btrim(name)) > 0),
  parent_id  uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_categories_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT product_categories_parent_fk FOREIGN KEY (seller_id, parent_id)
    REFERENCES public.product_categories (seller_id, id),
  CONSTRAINT product_categories_not_own_parent CHECK (parent_id IS DISTINCT FROM id)
);
CREATE INDEX idx_product_categories_seller_parent ON public.product_categories (seller_id, parent_id);

-- ---------------------------------------------------------------------------
-- products
-- ---------------------------------------------------------------------------
CREATE TABLE public.products (
  id          uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  category_id uuid,
  sku         text NOT NULL CHECK (length(btrim(sku)) > 0),
  name        text NOT NULL CHECK (length(btrim(name)) > 0),
  cost_price  numeric(14, 2) NOT NULL CHECK (cost_price >= 0),
  sale_price  numeric(14, 2) NOT NULL CHECK (sale_price >= 0),
  is_active   boolean NOT NULL DEFAULT true,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT products_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT products_seller_sku_key UNIQUE (seller_id, sku),
  CONSTRAINT products_category_fk FOREIGN KEY (seller_id, category_id)
    REFERENCES public.product_categories (seller_id, id)
);
CREATE INDEX idx_products_seller_category ON public.products (seller_id, category_id);
CREATE TRIGGER products_touch_updated_at BEFORE UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();

-- ---------------------------------------------------------------------------
-- customers (marketing consent lives here)
-- ---------------------------------------------------------------------------
CREATE TABLE public.customers (
  id                     uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id              uuid NOT NULL REFERENCES public.sellers (id),
  code                   text NOT NULL CHECK (length(btrim(code)) > 0),
  first_name             text,
  last_name              text,
  phone                  text,
  email                  text,
  birth_date             date,
  city                   text,
  marketing_consent      boolean NOT NULL DEFAULT false,
  archived_for_marketing boolean NOT NULL DEFAULT false,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT customers_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT customers_seller_code_key UNIQUE (seller_id, code)
);
CREATE INDEX idx_customers_seller_created_at ON public.customers (seller_id, created_at);
CREATE TRIGGER customers_touch_updated_at BEFORE UPDATE ON public.customers
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();

-- ---------------------------------------------------------------------------
-- invoices
-- status is a closed set so the GR-08 exclusion list below is exhaustive.
-- ---------------------------------------------------------------------------
CREATE TABLE public.invoices (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  customer_id     uuid,
  order_number    text NOT NULL CHECK (length(btrim(order_number)) > 0),
  status          text NOT NULL
                  CHECK (status IN ('completed', 'returned', 'cancelled', 'fraudulent', 'invalid')),
  subtotal        numeric(14, 2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  discount_amount numeric(14, 2) NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),
  shipping_cost   numeric(14, 2) NOT NULL DEFAULT 0 CHECK (shipping_cost >= 0),
  tax_amount      numeric(14, 2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  total_amount    numeric(14, 2) NOT NULL DEFAULT 0 CHECK (total_amount >= 0),
  net_profit      numeric(14, 2) NOT NULL DEFAULT 0,
  purchased_at    timestamptz NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT invoices_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT invoices_seller_order_number_key UNIQUE (seller_id, order_number),
  CONSTRAINT invoices_customer_fk FOREIGN KEY (seller_id, customer_id)
    REFERENCES public.customers (seller_id, id)
);
CREATE INDEX idx_invoices_seller_purchased_at ON public.invoices (seller_id, purchased_at);
CREATE INDEX idx_invoices_seller_customer_purchased_at ON public.invoices (seller_id, customer_id, purchased_at);
CREATE TRIGGER invoices_touch_updated_at BEFORE UPDATE ON public.invoices
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();

-- ---------------------------------------------------------------------------
-- invoice_items (basis of real net profit)
-- ---------------------------------------------------------------------------
CREATE TABLE public.invoice_items (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  invoice_id      uuid NOT NULL,
  product_id      uuid NOT NULL,
  quantity        integer NOT NULL CHECK (quantity > 0),
  unit_price      numeric(14, 2) NOT NULL CHECK (unit_price >= 0),
  discount_amount numeric(14, 2) NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),
  cost_price      numeric(14, 2) NOT NULL CHECK (cost_price >= 0),
  net_profit      numeric(14, 2) NOT NULL,
  CONSTRAINT invoice_items_invoice_fk FOREIGN KEY (seller_id, invoice_id)
    REFERENCES public.invoices (seller_id, id) ON DELETE CASCADE,
  CONSTRAINT invoice_items_product_fk FOREIGN KEY (seller_id, product_id)
    REFERENCES public.products (seller_id, id)
);
CREATE INDEX idx_invoice_items_seller_invoice ON public.invoice_items (seller_id, invoice_id);
CREATE INDEX idx_invoice_items_seller_product ON public.invoice_items (seller_id, product_id);

-- ---------------------------------------------------------------------------
-- inventory_events (signed stock ledger; on-hand = SUM(quantity))
-- ---------------------------------------------------------------------------
CREATE TABLE public.inventory_events (
  id          uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  product_id  uuid NOT NULL,
  event_type  text NOT NULL CHECK (event_type IN ('receipt', 'sale', 'return', 'adjustment', 'damage')),
  quantity    integer NOT NULL,
  occurred_at timestamptz NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inventory_events_product_fk FOREIGN KEY (seller_id, product_id)
    REFERENCES public.products (seller_id, id),
  CONSTRAINT inventory_events_quantity_sign CHECK (
    (event_type IN ('receipt', 'return') AND quantity > 0) OR
    (event_type IN ('sale', 'damage')    AND quantity < 0) OR
    (event_type = 'adjustment'           AND quantity <> 0)
  )
);
CREATE INDEX idx_inventory_events_seller_product_time
  ON public.inventory_events (seller_id, product_id, occurred_at);

-- ---------------------------------------------------------------------------
-- RLS + policies + tenant trigger + grants for every tenant table
-- ---------------------------------------------------------------------------

-- product_categories
ALTER TABLE public.product_categories ENABLE ROW LEVEL SECURITY;
CREATE POLICY product_categories_tenant_select ON public.product_categories FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_categories_tenant_insert ON public.product_categories FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_categories_tenant_update ON public.product_categories FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_categories_tenant_delete ON public.product_categories FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER product_categories_enforce_seller_id BEFORE INSERT OR UPDATE ON public.product_categories
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.product_categories FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_categories TO authenticated;

-- products
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
CREATE POLICY products_tenant_select ON public.products FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY products_tenant_insert ON public.products FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY products_tenant_update ON public.products FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY products_tenant_delete ON public.products FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER products_enforce_seller_id BEFORE INSERT OR UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.products FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.products TO authenticated;

-- customers
ALTER TABLE public.customers ENABLE ROW LEVEL SECURITY;
CREATE POLICY customers_tenant_select ON public.customers FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customers_tenant_insert ON public.customers FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customers_tenant_update ON public.customers FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customers_tenant_delete ON public.customers FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER customers_enforce_seller_id BEFORE INSERT OR UPDATE ON public.customers
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.customers FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.customers TO authenticated;

-- invoices
ALTER TABLE public.invoices ENABLE ROW LEVEL SECURITY;
CREATE POLICY invoices_tenant_select ON public.invoices FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY invoices_tenant_insert ON public.invoices FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY invoices_tenant_update ON public.invoices FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY invoices_tenant_delete ON public.invoices FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER invoices_enforce_seller_id BEFORE INSERT OR UPDATE ON public.invoices
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.invoices FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.invoices TO authenticated;

-- invoice_items
ALTER TABLE public.invoice_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY invoice_items_tenant_select ON public.invoice_items FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY invoice_items_tenant_insert ON public.invoice_items FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY invoice_items_tenant_update ON public.invoice_items FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY invoice_items_tenant_delete ON public.invoice_items FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER invoice_items_enforce_seller_id BEFORE INSERT OR UPDATE ON public.invoice_items
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.invoice_items FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.invoice_items TO authenticated;

-- inventory_events
ALTER TABLE public.inventory_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_events_tenant_select ON public.inventory_events FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY inventory_events_tenant_insert ON public.inventory_events FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY inventory_events_tenant_update ON public.inventory_events FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY inventory_events_tenant_delete ON public.inventory_events FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER inventory_events_enforce_seller_id BEFORE INSERT OR UPDATE ON public.inventory_events
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.inventory_events FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.inventory_events TO authenticated;

-- ---------------------------------------------------------------------------
-- GR-08: the single SQL definition of a "valid invoice".
-- security_invoker => the caller's RLS applies through the view.
-- ---------------------------------------------------------------------------
CREATE VIEW public.v_valid_invoices WITH (security_invoker = true) AS
SELECT *
FROM public.invoices
WHERE status NOT IN ('cancelled', 'fraudulent', 'invalid');
REVOKE ALL ON public.v_valid_invoices FROM anon;
GRANT SELECT ON public.v_valid_invoices TO authenticated;

-- +migrate Down

DROP VIEW IF EXISTS public.v_valid_invoices;
DROP POLICY IF EXISTS inventory_events_tenant_delete ON public.inventory_events;
DROP POLICY IF EXISTS inventory_events_tenant_update ON public.inventory_events;
DROP POLICY IF EXISTS inventory_events_tenant_insert ON public.inventory_events;
DROP POLICY IF EXISTS inventory_events_tenant_select ON public.inventory_events;
DROP TRIGGER IF EXISTS inventory_events_enforce_seller_id ON public.inventory_events;
DROP POLICY IF EXISTS invoice_items_tenant_delete ON public.invoice_items;
DROP POLICY IF EXISTS invoice_items_tenant_update ON public.invoice_items;
DROP POLICY IF EXISTS invoice_items_tenant_insert ON public.invoice_items;
DROP POLICY IF EXISTS invoice_items_tenant_select ON public.invoice_items;
DROP TRIGGER IF EXISTS invoice_items_enforce_seller_id ON public.invoice_items;
DROP POLICY IF EXISTS invoices_tenant_delete ON public.invoices;
DROP POLICY IF EXISTS invoices_tenant_update ON public.invoices;
DROP POLICY IF EXISTS invoices_tenant_insert ON public.invoices;
DROP POLICY IF EXISTS invoices_tenant_select ON public.invoices;
DROP TRIGGER IF EXISTS invoices_enforce_seller_id ON public.invoices;
DROP POLICY IF EXISTS customers_tenant_delete ON public.customers;
DROP POLICY IF EXISTS customers_tenant_update ON public.customers;
DROP POLICY IF EXISTS customers_tenant_insert ON public.customers;
DROP POLICY IF EXISTS customers_tenant_select ON public.customers;
DROP TRIGGER IF EXISTS customers_enforce_seller_id ON public.customers;
DROP POLICY IF EXISTS products_tenant_delete ON public.products;
DROP POLICY IF EXISTS products_tenant_update ON public.products;
DROP POLICY IF EXISTS products_tenant_insert ON public.products;
DROP POLICY IF EXISTS products_tenant_select ON public.products;
DROP TRIGGER IF EXISTS products_enforce_seller_id ON public.products;
DROP POLICY IF EXISTS product_categories_tenant_delete ON public.product_categories;
DROP POLICY IF EXISTS product_categories_tenant_update ON public.product_categories;
DROP POLICY IF EXISTS product_categories_tenant_insert ON public.product_categories;
DROP POLICY IF EXISTS product_categories_tenant_select ON public.product_categories;
DROP TRIGGER IF EXISTS product_categories_enforce_seller_id ON public.product_categories;
DROP POLICY IF EXISTS sellers_select_own ON public.sellers;

DROP TABLE IF EXISTS public.inventory_events;
DROP TABLE IF EXISTS public.invoice_items;
DROP TABLE IF EXISTS public.invoices;
DROP TABLE IF EXISTS public.customers;
DROP TABLE IF EXISTS public.products;
DROP TABLE IF EXISTS public.product_categories;
DROP TABLE IF EXISTS public.sellers;

DROP FUNCTION IF EXISTS app.touch_updated_at();
DROP FUNCTION IF EXISTS app.enforce_seller_id();
DROP FUNCTION IF EXISTS app.current_seller_id();
DROP SCHEMA IF EXISTS app;
