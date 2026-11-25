-- +migrate Up
CREATE TABLE public.revenue_goals (
  seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
  horizon_months integer NOT NULL CHECK (horizon_months IN (3,6,12)),
  month_start date NOT NULL,
  month_end date NOT NULL CHECK (month_end BETWEEN month_start AND month_start + 366),
  target numeric(16,0) NOT NULL CHECK (target BETWEEN 1 AND 1e13),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id,horizon_months,month_start)
);
ALTER TABLE public.revenue_goals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.revenue_goals FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.revenue_goals TO authenticated;
CREATE POLICY revenue_goals_read ON public.revenue_goals FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY revenue_goals_owner ON public.revenue_goals FOR ALL TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE TRIGGER revenue_goals_enforce_seller_id BEFORE INSERT OR UPDATE ON public.revenue_goals
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER zz_revenue_goals_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.revenue_goals
  FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.revenue_goals) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Revenue targets exist';
  END IF;
END $$;
DROP TABLE public.revenue_goals;
