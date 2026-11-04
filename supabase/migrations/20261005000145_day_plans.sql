-- =============================================================================
-- 20261005000145_day_plans
-- «برنامه امروز»: the day's actions toward the profit goal, approved with one
-- tap by the owner. The plan itself is built in the app from what already
-- exists (pending no-incentive suggestions, the win-back campaign, today's
-- calls, the till add-on); each approval still goes through its own function
-- and gates (decide_suggestion, the campaign gates). Only actions that give no
-- money away are approved together; anything with a discount or credit stays
-- a separate decision (GR-07).
-- - day_plans: what was proposed and approved, by whom and when, with the
--   profit needed that day and what the plan was expected to bring (GR-09).
-- - public.record_day_plan(day, needed, expected, items): owner only; one row
--   per day (a second approval the same day adds to it).
-- Down: refused while plans exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.day_plans (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  day         date NOT NULL,
  needed      numeric(14, 2),
  expected    numeric(14, 2) NOT NULL DEFAULT 0,
  items       jsonb NOT NULL DEFAULT '[]',
  approved_by uuid,
  approved_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT day_plans_items_check CHECK (jsonb_typeof(items) = 'array' AND jsonb_array_length(items) <= 100),
  CONSTRAINT day_plans_day_unique UNIQUE (seller_id, day)
);
COMMENT ON TABLE public.day_plans IS 'the day''s actions toward the profit goal the owner approved together (0145)';
CREATE INDEX idx_day_plans_seller_approved ON public.day_plans (seller_id, approved_at);
ALTER TABLE public.day_plans ENABLE ROW LEVEL SECURITY;
CREATE POLICY day_plans_tenant_select ON public.day_plans FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY day_plans_definer_tenant ON public.day_plans FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.day_plans FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.day_plans TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.day_plans TO app_definer;
CREATE TRIGGER day_plans_enforce_seller_id BEFORE INSERT OR UPDATE ON public.day_plans
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER day_plans_audit AFTER INSERT OR DELETE OR UPDATE ON public.day_plans
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('day_plans', 'seller_id', 'day,needed,expected');

-- p_items: [{kind, id?, title, expected}, ...] as the owner approved them
CREATE OR REPLACE FUNCTION public.record_day_plan(p_day date, p_needed numeric, p_expected numeric, p_items jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_today date := (now() AT TIME ZONE app.business_tz())::date; v_id uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه برنامه روز را تأیید می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_day IS NULL OR p_day NOT BETWEEN v_today - 62 AND v_today + 1 THEN RAISE EXCEPTION 'روز نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF jsonb_typeof(coalesce(p_items, '[]')) <> 'array' OR jsonb_array_length(coalesce(p_items, '[]')) > 50 THEN
    RAISE EXCEPTION 'فهرست نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.day_plans (seller_id, day, needed, expected, items, approved_by)
  VALUES (v_seller, p_day, round(p_needed), round(greatest(coalesce(p_expected, 0), 0)), coalesce(p_items, '[]'), app.current_user_id())
  ON CONFLICT (seller_id, day) DO UPDATE SET items = public.day_plans.items || EXCLUDED.items,
    expected = public.day_plans.expected + EXCLUDED.expected, needed = EXCLUDED.needed, approved_by = EXCLUDED.approved_by, approved_at = now()
  RETURNING id INTO v_id;
  RETURN v_id;
END
$function$;
ALTER FUNCTION public.record_day_plan(date, numeric, numeric, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.record_day_plan(date, numeric, numeric, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_day_plan(date, numeric, numeric, jsonb) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.day_plans) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'day plans exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.record_day_plan(date, numeric, numeric, jsonb);
DROP TABLE IF EXISTS public.day_plans;
