-- +migrate Up
INSERT INTO public.billing_plans(key,name_fa,monthly_toman,active,support)
VALUES ('assisted_quarter','پایه با پشتیبانی اجرایی',6666667,true,'standard');

CREATE OR REPLACE FUNCTION app.billing_price(p_plan text, p_months integer, p_coupon text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE pl public.billing_plans%ROWTYPE; v_dur numeric; c public.billing_coupons%ROWTYPE; v_code text := nullif(upper(btrim(p_coupon)), '');
  v_list numeric; v_amount numeric; v_floor numeric; v_size jsonb; v_mult numeric := 1;
BEGIN
  SELECT * INTO pl FROM public.billing_plans WHERE key = p_plan AND active;
  IF pl.monthly_toman IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'plan'); END IF;
  SELECT discount_pct INTO v_dur FROM public.billing_durations WHERE months = p_months AND active;
  IF v_dur IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'months'); END IF;
  IF p_plan = 'assisted_quarter' THEN
    IF p_months IS DISTINCT FROM 3 THEN RETURN jsonb_build_object('ok', false, 'reason', 'months'); END IF;
    IF v_code IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'coupon'); END IF;
    RETURN jsonb_build_object('ok', true, 'amount_rial', 200000000, 'list_rial', 200000000,
      'duration_pct', 0, 'coupon_pct', NULL, 'support', pl.support, 'size', NULL);
  END IF;
  IF v_code IS NOT NULL THEN
    SELECT * INTO c FROM public.billing_coupons WHERE code = v_code;
    IF NOT FOUND OR NOT c.active OR (c.valid_until IS NOT NULL AND c.valid_until < now())
       OR (c.max_redemptions IS NOT NULL AND c.redeemed >= c.max_redemptions)
       OR (c.months IS NOT NULL AND NOT (p_months = ANY (c.months))) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'coupon');
    END IF;
  END IF;
  IF pl.floor_monthly_toman IS NOT NULL THEN
    v_size := app.store_size();
    v_mult := (v_size ->> 'multiplier')::numeric;
  END IF;
  v_list := round(pl.monthly_toman * v_mult) * p_months * 10;
  v_amount := round(v_list * (1 - v_dur / 100) * (1 - coalesce(c.percent_off, 0) / 100) / 10) * 10;
  IF pl.floor_monthly_toman IS NOT NULL THEN
    v_floor := round(pl.floor_monthly_toman * p_months * 10 * (1 - v_dur / 100) / 10) * 10;
    v_amount := greatest(v_amount, least(v_floor, round(v_list * (1 - v_dur / 100) / 10) * 10));
  END IF;
  RETURN jsonb_build_object('ok', true, 'list_rial', v_list, 'amount_rial', v_amount, 'duration_pct', v_dur,
                            'coupon', CASE WHEN v_code IS NOT NULL THEN v_code END, 'coupon_pct', c.percent_off,
                            'support', pl.support, 'success_rate_pct', pl.success_rate_pct, 'success_cap_multiple', pl.success_cap_multiple,
                            'size', v_size);
END
$function$;

-- +migrate Down
DELETE FROM public.billing_plans WHERE key = 'assisted_quarter';

CREATE OR REPLACE FUNCTION app.billing_price(p_plan text, p_months integer, p_coupon text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE pl public.billing_plans%ROWTYPE; v_dur numeric; c public.billing_coupons%ROWTYPE; v_code text := nullif(upper(btrim(p_coupon)), '');
  v_list numeric; v_amount numeric; v_floor numeric; v_size jsonb; v_mult numeric := 1;
BEGIN
  SELECT * INTO pl FROM public.billing_plans WHERE key = p_plan AND active;
  IF pl.monthly_toman IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'plan'); END IF;
  SELECT discount_pct INTO v_dur FROM public.billing_durations WHERE months = p_months AND active;
  IF v_dur IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'months'); END IF;
  IF v_code IS NOT NULL THEN
    SELECT * INTO c FROM public.billing_coupons WHERE code = v_code;
    IF NOT FOUND OR NOT c.active OR (c.valid_until IS NOT NULL AND c.valid_until < now())
       OR (c.max_redemptions IS NOT NULL AND c.redeemed >= c.max_redemptions)
       OR (c.months IS NOT NULL AND NOT (p_months = ANY (c.months))) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'coupon');
    END IF;
  END IF;
  IF pl.floor_monthly_toman IS NOT NULL THEN
    v_size := app.store_size();
    v_mult := (v_size ->> 'multiplier')::numeric;
  END IF;
  v_list := round(pl.monthly_toman * v_mult) * p_months * 10;
  v_amount := round(v_list * (1 - v_dur / 100) * (1 - coalesce(c.percent_off, 0) / 100) / 10) * 10;
  IF pl.floor_monthly_toman IS NOT NULL THEN
    v_floor := round(pl.floor_monthly_toman * p_months * 10 * (1 - v_dur / 100) / 10) * 10;
    v_amount := greatest(v_amount, least(v_floor, round(v_list * (1 - v_dur / 100) / 10) * 10));
  END IF;
  RETURN jsonb_build_object('ok', true, 'list_rial', v_list, 'amount_rial', v_amount, 'duration_pct', v_dur,
                            'coupon', CASE WHEN v_code IS NOT NULL THEN v_code END, 'coupon_pct', c.percent_off,
                            'support', pl.support, 'success_rate_pct', pl.success_rate_pct, 'success_cap_multiple', pl.success_cap_multiple,
                            'size', v_size);
END
$function$;
