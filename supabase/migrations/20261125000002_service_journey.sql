-- +migrate Up
CREATE TABLE public.service_journeys (
  seller_id uuid PRIMARY KEY REFERENCES public.sellers(id),
  path text NOT NULL CHECK(path IN ('history','partial','new')),
  started_at timestamptz NOT NULL DEFAULT now(),
  delivered_at timestamptz,
  acted_at timestamptz,
  CHECK (acted_at IS NULL OR delivered_at IS NOT NULL)
);
CREATE TRIGGER service_journeys_enforce_seller_id BEFORE INSERT OR UPDATE ON public.service_journeys
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER zz_service_journeys_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.service_journeys
  FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
ALTER TABLE public.service_journeys ENABLE ROW LEVEL SECURITY;
CREATE POLICY service_owner ON public.service_journeys FOR ALL TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
REVOKE ALL ON public.service_journeys FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.service_journeys TO authenticated;
GRANT INSERT (seller_id,path), UPDATE(path,delivered_at,acted_at) ON public.service_journeys TO authenticated;

CREATE OR REPLACE FUNCTION public.service_review_period()
RETURNS TABLE(lo timestamptz, hi timestamptz, contract boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH term AS (
    SELECT covers_from, covers_until FROM public.billing_payments
    WHERE seller_id = app.current_seller_id() AND status='paid' AND kind='subscription'
      AND months=3 AND covers_from <= now()
    ORDER BY covers_from DESC LIMIT 1
  ) SELECT coalesce((SELECT covers_from FROM term), now()-interval '90 days'),
    least(coalesce((SELECT covers_until FROM term),now()),now()), EXISTS (SELECT 1 FROM term)
    WHERE app.sees_owner_views()
$$;
ALTER FUNCTION public.service_review_period() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.service_review_period() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.service_review_period() TO authenticated;

-- +migrate Down
DROP FUNCTION public.service_review_period();
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.service_journeys) AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN
    RAISE EXCEPTION 'Service journey history exists';
  END IF;
END $$;
DROP TABLE public.service_journeys;
