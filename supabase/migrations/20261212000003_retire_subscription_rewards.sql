-- +migrate Up
ALTER TABLE public.billing_payments DISABLE TRIGGER billing_payments_store_referral;
REVOKE EXECUTE ON FUNCTION public.operator_set_goal_guarantee(integer) FROM authenticated;
CREATE OR REPLACE FUNCTION public.record_store_referral(p_kind text, p_code text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  RETURN 'retired';
END
$function$;
CREATE OR REPLACE FUNCTION public.goal_guarantee_settle(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := least(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  g public.profit_goals%ROWTYPE; v_actual numeric; v_committed numeric; v_late integer; v_status text; v_rec jsonb; v_gap boolean;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'دسترسی به ارزیابی هدف مجاز نیست.' USING ERRCODE = '42501';
  END IF;
  FOR g IN SELECT pg.* FROM public.profit_goals pg
            WHERE pg.seller_id = v_seller AND pg.month_end + 7 <= v_as_of AND (pg.proposal ->> 'committed') IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.goal_guarantee_grants x WHERE x.goal_id = pg.id)
            ORDER BY pg.month_end
  LOOP
    v_committed := (g.proposal ->> 'committed')::numeric;
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1);
    -- the owner's part: every decision of the period taken within 3 days
    SELECT (SELECT count(*) FROM public.campaigns x WHERE x.seller_id = v_seller AND x.requires_approval
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status NOT IN ('draft', 'pending_approval') THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
         + (SELECT count(*) FROM public.smart_suggestions x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status <> 'pending_approval' THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
         + (SELECT count(*) FROM public.bundle_offers x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.decided_at, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
      INTO v_late;
    -- 0196: the sales of the period recorded in full (no busy day without an invoice, cash counted not over the books):
    -- the goal is judged on recorded sales, so a period recorded in part is never a guarantee month
    v_rec := app.recording_check(g.month_start, g.month_end);
    v_gap := NOT coalesce((v_rec ->> 'complete')::boolean, true);
    v_status := CASE WHEN v_actual >= v_committed THEN 'reached'
                     WHEN v_gap OR v_late > 0 THEN 'not_eligible' ELSE 'noted' END;
    INSERT INTO public.goal_guarantee_grants (seller_id, goal_id, committed, actual, status, months, evidence)
    VALUES (v_seller,g.id,v_committed,round(v_actual),v_status,0,
      jsonb_build_object('period',jsonb_build_array(g.month_start,g.month_end),'decisions_late',v_late,'recording',v_rec,
        'reason',CASE WHEN v_gap THEN 'sales not recorded in full' WHEN v_status='reached' THEN 'goal reached' ELSE 'goal missed' END))
    ON CONFLICT (goal_id) DO NOTHING;
  END LOOP;
  RETURN (SELECT coalesce(jsonb_agg(to_jsonb(x) - 'seller_id' ORDER BY x.created_at DESC), '[]') FROM public.goal_guarantee_grants x WHERE x.seller_id = v_seller);
END
$function$;

-- +migrate Down
ALTER TABLE public.billing_payments ENABLE TRIGGER billing_payments_store_referral;
GRANT EXECUTE ON FUNCTION public.operator_set_goal_guarantee(integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_store_referral(p_kind text, p_code text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_user uuid := app.current_user_id(); v_ref uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RETURN 'not_owner'; END IF;
  IF p_kind NOT IN ('s', 'g', 'i', 'p', 'm', 'f', 'w') OR p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' THEN RETURN 'invalid'; END IF;
  IF (SELECT created_at FROM public.sellers WHERE id = v_seller) < now() - interval '2 days' THEN RETURN 'too_late'; END IF;
  IF EXISTS (SELECT 1 FROM public.store_referrals WHERE referred_seller_id = v_seller) THEN RETURN 'already'; END IF;
  IF EXISTS (SELECT 1 FROM public.billing_payments WHERE seller_id = v_seller AND status = 'paid') THEN RETURN 'too_late'; END IF;
  v_ref := CASE p_kind
    WHEN 's' THEN (SELECT id FROM public.sellers WHERE ref_code = p_code)
    WHEN 'g' THEN (SELECT seller_id FROM public.gift_links WHERE code = p_code)
    WHEN 'i' THEN (SELECT seller_id FROM public.receipt_requests WHERE code = p_code)
    WHEN 'p' THEN (SELECT seller_id FROM public.preorders WHERE code = p_code)
    WHEN 'm' THEN (SELECT seller_id FROM public.customers WHERE page_code = p_code)
    WHEN 'f' THEN (SELECT seller_id FROM public.feedback_requests WHERE code = p_code)
    WHEN 'w' THEN (SELECT seller_id FROM public.success_cards WHERE code = p_code) END;   -- 0197: a success card
  IF v_ref IS NULL THEN RETURN 'unknown'; END IF;
  IF v_ref = v_seller THEN RETURN 'self'; END IF;
  -- the same person on both sides (an owner opening a second store) is not a referral
  IF EXISTS (SELECT 1 FROM public.seller_members a JOIN public.seller_members b ON b.user_id = a.user_id
              WHERE a.seller_id = v_ref AND b.seller_id = v_seller AND a.role = 'owner') OR
     EXISTS (SELECT 1 FROM public.seller_members m WHERE m.seller_id = v_ref AND m.user_id = v_user) THEN
    RETURN 'self';
  END IF;
  INSERT INTO public.store_referrals (seller_id, referred_seller_id, source) VALUES (v_ref, v_seller, p_kind)
  ON CONFLICT (referred_seller_id) DO NOTHING;
  PERFORM app.audit_append(v_seller, 'store.referred', 'seller', v_seller, NULL, jsonb_build_object('source', p_kind));
  RETURN 'recorded';
END
$function$;
CREATE OR REPLACE FUNCTION public.goal_guarantee_settle(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := least(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  g public.profit_goals%ROWTYPE; v_actual numeric; v_committed numeric; v_late integer; v_months smallint; v_status text; v_sub boolean; v_rec jsonb; v_gap boolean;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'فقط مالک فروشگاه ضمانت هدف را می‌بیند.' USING ERRCODE = '42501';
  END IF;
  SELECT months INTO v_months FROM public.billing_goal_guarantee;
  FOR g IN SELECT pg.* FROM public.profit_goals pg
            WHERE pg.seller_id = v_seller AND pg.month_end + 7 <= v_as_of AND (pg.proposal ->> 'committed') IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.goal_guarantee_grants x WHERE x.goal_id = pg.id)
            ORDER BY pg.month_end
  LOOP
    v_committed := (g.proposal ->> 'committed')::numeric;
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1);
    -- the owner's part: every decision of the period taken within 3 days
    SELECT (SELECT count(*) FROM public.campaigns x WHERE x.seller_id = v_seller AND x.requires_approval
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status NOT IN ('draft', 'pending_approval') THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
         + (SELECT count(*) FROM public.smart_suggestions x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status <> 'pending_approval' THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
         + (SELECT count(*) FROM public.bundle_offers x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.decided_at, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
      INTO v_late;
    -- 0196: the sales of the period recorded in full (no busy day without an invoice, cash counted not over the books):
    -- the goal is judged on recorded sales, so a period recorded in part is never a guarantee month
    v_rec := app.recording_check(g.month_start, g.month_end);
    v_gap := NOT coalesce((v_rec ->> 'complete')::boolean, true);
    v_sub := EXISTS (SELECT 1 FROM public.subscriptions s WHERE s.seller_id = v_seller);
    v_status := CASE WHEN v_actual >= v_committed THEN 'reached' WHEN v_late > 0 OR v_months = 0 OR v_gap THEN 'not_eligible'
                     WHEN v_sub THEN 'granted' ELSE 'noted' END;
    INSERT INTO public.goal_guarantee_grants (seller_id, goal_id, committed, actual, status, months, evidence)
    VALUES (v_seller, g.id, v_committed, round(v_actual), v_status, CASE WHEN v_status = 'granted' THEN v_months ELSE 0 END,
            jsonb_build_object('period', jsonb_build_array(g.month_start, g.month_end), 'decisions_late', v_late, 'guarantee_months', v_months, 'recording', v_rec,
              'reason', CASE v_status WHEN 'reached' THEN 'the committed goal was reached'
                                      WHEN 'not_eligible' THEN CASE WHEN v_months = 0 THEN 'the guarantee is off' WHEN v_late > 0 THEN 'decisions waited more than ' || app.gs_decision_days() || ' days for the owner'
                                                                  ELSE 'the period''s sales were not recorded in full (busy days without an invoice, or cash counted over the books)' END
                                      WHEN 'noted' THEN 'missed; no subscription to extend (a store the operator runs)'
                                      ELSE 'missed though every decision was taken within 3 days' END,
              'rule', 'judged 7 days after the end on valid completed invoices; granted when actual < committed, no decision waited over ' || app.gs_decision_days() || ' days and the sales were recorded in full'));
    IF v_status = 'granted' THEN
      UPDATE public.subscriptions SET paid_until = greatest(now(), trial_ends_at, coalesce(paid_until, now())) + make_interval(months => v_months), updated_at = now()
       WHERE seller_id = v_seller;
      PERFORM app.audit_append(v_seller, 'billing.goal_guarantee', 'profit_goal', g.id, NULL,
        jsonb_build_object('months', v_months, 'committed', v_committed, 'actual', round(v_actual)));
    END IF;
  END LOOP;
  RETURN (SELECT coalesce(jsonb_agg(to_jsonb(x) - 'seller_id' ORDER BY x.created_at DESC), '[]') FROM public.goal_guarantee_grants x WHERE x.seller_id = v_seller);
END
$function$;
