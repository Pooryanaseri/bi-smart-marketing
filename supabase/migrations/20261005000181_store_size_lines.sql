-- =============================================================================
-- 20261005000181_store_size_lines
-- The store's size counts purchases (invoices), the work the app does per
-- customer and sale; but several walk-in customers' purchases put into one
-- invoice would hide them. Their item lines cannot hide (each leaves the stock),
-- so the size is the larger of:
--   invoices, and item lines ÷ lines per invoice (4 by default: twice and more
--   the sample stores' 1.8 to 1.9 lines an invoice; an ordinary store is
--   measured by its invoices).
-- - billing_size_settings (one row, the operator's): lines_per_invoice.
-- - app.store_size(): the same as 0180 on that measure; the evidence adds the
--   lines, the equivalent invoices and which one counted.
-- - operator_set_lines_per_invoice(n) (audited); in operator_billing_state.
-- Down: 0180's store_size and operator_billing_state back; the setting dropped.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.billing_size_settings (
  id                 boolean PRIMARY KEY DEFAULT true CHECK (id),
  lines_per_invoice  numeric(4, 1) NOT NULL DEFAULT 4 CHECK (lines_per_invoice BETWEEN 1 AND 50),
  updated_at         timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.billing_size_settings IS 'how many item lines count as one invoice for the store size (0181); the operator''s; one row';
INSERT INTO public.billing_size_settings (id) VALUES (true);
ALTER TABLE public.billing_size_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_size_settings_read ON public.billing_size_settings FOR SELECT TO authenticated, app_definer USING (true);
REVOKE ALL ON public.billing_size_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_size_settings TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION app.store_size()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.current_seller_id(); v_n integer := 0; v_first timestamptz; v_days integer; v_monthly integer; v_basis text;
  v_lines integer := 0; v_lpi numeric; v_equiv integer; v_measure integer; v_by text;
  b public.billing_size_bands%ROWTYPE;
BEGIN
  IF v_seller IS NOT NULL THEN
    SELECT min(i.purchased_at) INTO v_first FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < now();
    SELECT count(*) INTO v_n FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= now() - interval '90 days' AND i.purchased_at < now();
    -- 0181: the item lines of the same invoices: several customers' purchases put into one invoice still show here
    SELECT count(*) INTO v_lines FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
     WHERE it.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= now() - interval '90 days' AND i.purchased_at < now();
  END IF;
  SELECT s.lines_per_invoice INTO v_lpi FROM public.billing_size_settings s;
  v_lpi := coalesce(v_lpi, 4);
  v_equiv := floor(v_lines / v_lpi);
  v_measure := greatest(v_n, v_equiv);
  v_by := CASE WHEN v_equiv > v_n THEN 'lines' ELSE 'invoices' END;
  v_days := CASE WHEN v_first IS NULL THEN 0 ELSE least(90, greatest(1, ceil(extract(epoch FROM now() - v_first) / 86400)::integer)) END;
  IF v_first IS NULL OR (v_days < 90 AND v_measure < 50) THEN
    v_basis := 'new_store';
    SELECT * INTO b FROM public.billing_size_bands ORDER BY min_monthly_invoices LIMIT 1;
  ELSE
    v_basis := CASE WHEN v_days < 90 THEN 'short_history' ELSE 'last_90_days' END;
    v_monthly := round(v_measure * 30.0 / v_days);
    SELECT * INTO b FROM public.billing_size_bands WHERE min_monthly_invoices <= v_monthly ORDER BY min_monthly_invoices DESC LIMIT 1;
  END IF;
  RETURN jsonb_build_object('band', b.key, 'name_fa', b.name_fa, 'multiplier', coalesce(b.multiplier, 1), 'invoices', v_n, 'days', v_days,
    'monthly_invoices', v_monthly, 'basis', v_basis, 'measured_at', now(),
    'lines', v_lines, 'lines_per_invoice', v_lpi, 'equivalent_invoices', v_equiv, 'measured_by', v_by,
    'rule', 'the larger of the valid completed invoices and their item lines ÷ lines per invoice, of the last 90 days '
         || '(or of the days the store has), a month = that × 30 ÷ days; '
         || 'under 50 invoices before 90 days: the smallest band; the band = the highest one whose minimum is reached');
END
$function$;

CREATE FUNCTION public.operator_set_lines_per_invoice(p_lines numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_lines IS NULL OR p_lines NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'ردیف در هر فاکتور بین ۱ و ۵۰ باشد.' USING ERRCODE = '22023'; END IF;
  UPDATE public.billing_size_settings SET lines_per_invoice = p_lines, updated_at = now();
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'size_lines.set', jsonb_build_object('lines_per_invoice', p_lines));
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_lines_per_invoice(numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_lines_per_invoice(numeric) TO authenticated;

CREATE OR REPLACE FUNCTION public.operator_billing_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'plans', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.monthly_toman NULLS LAST, p.key), '[]') FROM public.billing_plans p),
    'durations', (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.months), '[]') FROM public.billing_durations d),
    'size_bands', (SELECT coalesce(jsonb_agg(to_jsonb(b) ORDER BY b.min_monthly_invoices), '[]') FROM public.billing_size_bands b),
    'lines_per_invoice', (SELECT s.lines_per_invoice FROM public.billing_size_settings s),
    'coupons', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.created_at DESC), '[]') FROM public.billing_coupons c),
    'stores', (SELECT coalesce(jsonb_object_agg(st, n), '{}') FROM (
                 SELECT app.subscription_state(s.id) ->> 'state' AS st, count(*) AS n FROM public.sellers s WHERE s.status = 'active' GROUP BY 1) x),
    'paid_30d_rial', (SELECT coalesce(sum(amount_rial), 0) FROM public.billing_payments WHERE status = 'paid' AND paid_at > now() - interval '30 days'),
    'payments', (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
                   SELECT p.created_at, s.name AS store, p.months, p.list_amount_rial, p.amount_rial, p.coupon_code, p.status, p.ref_id, p.kind,
                          p.plan_key, p.size_band
                   FROM public.billing_payments p JOIN public.sellers s ON s.id = p.seller_id ORDER BY p.created_at DESC LIMIT 50) x),
    'fees', (SELECT coalesce(jsonb_agg(x ORDER BY x.computed_at DESC), '[]') FROM (
               SELECT f.id, s.name AS store, f.plan_key, f.period_start, f.period_end, f.actual, f.baseline, f.target, f.achievement,
                      f.fee_toman, f.status, f.waive_reason, f.computed_at
               FROM public.success_fees f JOIN public.sellers s ON s.id = f.seller_id ORDER BY f.computed_at DESC LIMIT 50) x));
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.store_size()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.current_seller_id(); v_n integer := 0; v_first timestamptz; v_days integer; v_monthly integer; v_basis text;
  b public.billing_size_bands%ROWTYPE;
BEGIN
  IF v_seller IS NOT NULL THEN
    SELECT min(i.purchased_at) INTO v_first FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < now();
    SELECT count(*) INTO v_n FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= now() - interval '90 days' AND i.purchased_at < now();
  END IF;
  v_days := CASE WHEN v_first IS NULL THEN 0 ELSE least(90, greatest(1, ceil(extract(epoch FROM now() - v_first) / 86400)::integer)) END;
  IF v_first IS NULL OR (v_days < 90 AND v_n < 50) THEN
    v_basis := 'new_store';
    SELECT * INTO b FROM public.billing_size_bands ORDER BY min_monthly_invoices LIMIT 1;
  ELSE
    v_basis := CASE WHEN v_days < 90 THEN 'short_history' ELSE 'last_90_days' END;
    v_monthly := round(v_n * 30.0 / v_days);
    SELECT * INTO b FROM public.billing_size_bands WHERE min_monthly_invoices <= v_monthly ORDER BY min_monthly_invoices DESC LIMIT 1;
  END IF;
  RETURN jsonb_build_object('band', b.key, 'name_fa', b.name_fa, 'multiplier', coalesce(b.multiplier, 1), 'invoices', v_n, 'days', v_days,
    'monthly_invoices', v_monthly, 'basis', v_basis, 'measured_at', now(),
    'rule', 'valid completed invoices of the last 90 days (or of the days the store has), a month = count × 30 ÷ days; '
         || 'under 50 invoices before 90 days: the smallest band; the band = the highest one whose minimum is reached');
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_billing_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'plans', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.monthly_toman NULLS LAST, p.key), '[]') FROM public.billing_plans p),
    'durations', (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.months), '[]') FROM public.billing_durations d),
    'size_bands', (SELECT coalesce(jsonb_agg(to_jsonb(b) ORDER BY b.min_monthly_invoices), '[]') FROM public.billing_size_bands b),
    'coupons', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.created_at DESC), '[]') FROM public.billing_coupons c),
    'stores', (SELECT coalesce(jsonb_object_agg(st, n), '{}') FROM (
                 SELECT app.subscription_state(s.id) ->> 'state' AS st, count(*) AS n FROM public.sellers s WHERE s.status = 'active' GROUP BY 1) x),
    'paid_30d_rial', (SELECT coalesce(sum(amount_rial), 0) FROM public.billing_payments WHERE status = 'paid' AND paid_at > now() - interval '30 days'),
    'payments', (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
                   SELECT p.created_at, s.name AS store, p.months, p.list_amount_rial, p.amount_rial, p.coupon_code, p.status, p.ref_id, p.kind,
                          p.plan_key, p.size_band
                   FROM public.billing_payments p JOIN public.sellers s ON s.id = p.seller_id ORDER BY p.created_at DESC LIMIT 50) x),
    'fees', (SELECT coalesce(jsonb_agg(x ORDER BY x.computed_at DESC), '[]') FROM (
               SELECT f.id, s.name AS store, f.plan_key, f.period_start, f.period_end, f.actual, f.baseline, f.target, f.achievement,
                      f.fee_toman, f.status, f.waive_reason, f.computed_at
               FROM public.success_fees f JOIN public.sellers s ON s.id = f.seller_id ORDER BY f.computed_at DESC LIMIT 50) x));
END
$function$;

DROP FUNCTION IF EXISTS public.operator_set_lines_per_invoice(numeric);
DROP TABLE IF EXISTS public.billing_size_settings;
