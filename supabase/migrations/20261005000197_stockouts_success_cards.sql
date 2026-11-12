-- =============================================================================
-- 20261005000197_stockouts_success_cards
-- 1. Sales lost to empty shelves. app.stockout_losses: per product whose stock
--    is really tracked (a receipt recorded, and the stock never below zero in
--    the 90 days: a store that sells without recording receipts is left out,
--    its zeros mean nothing), the days it was out all day (no stock at the
--    start, none at the end), its sales a day on the days it was in stock (14
--    in-stock days and 3 units at least), and its profit a unit (from its own
--    invoices, else price − cost): lost = days out × units a day × profit a
--    unit. A goal tool «stockouts»: half of it a month («assumed», like the
--    leaks); the list on the purchase page (public.stockout_report).
-- 2. A success card. When a goal period ended reached (valid invoices), the
--    owner may share a public page of it: the period, % of the goal reached and
--    growth over the store's own trend — percentages only, never amounts; the
--    store's name only if the owner says so; revoked at any time. A snapshot
--    (it never changes after). A store that signs up from the card counts as
--    brought by this store (0138: both get a month at its first payment).
-- Down: the bodies before back; the cards dropped (refused while cards or card
-- referrals exist, unless migrate.allow_data_loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on
-- Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- 1. Sales lost to empty shelves (the last 90 days)
CREATE FUNCTION app.stockout_losses(p_as_of date)
 RETURNS TABLE (product_id uuid, out_days integer, in_days integer, units_in numeric, velocity numeric, unit_profit numeric, lost_profit numeric, out_now boolean, last_out date)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH ev AS (
    SELECT e.product_id, (e.occurred_at AT TIME ZONE app.business_tz())::date AS day, sum(e.quantity) AS q, bool_or(e.event_type = 'receipt') AS receipt
      FROM public.inventory_events e WHERE e.occurred_at < app.day_start(p_as_of + 1) GROUP BY 1, 2),
  prod AS (
    SELECT ev.product_id, coalesce(sum(ev.q) FILTER (WHERE ev.day < p_as_of - 89), 0) AS opening, min(ev.day) AS first_day
      FROM ev JOIN public.products p ON p.id = ev.product_id AND p.is_active
     GROUP BY 1 HAVING bool_or(ev.receipt)),
  bal AS (
    SELECT pr.product_id, d::date AS day, pr.opening,
           pr.opening + sum(coalesce(ev.q, 0)) OVER (PARTITION BY pr.product_id ORDER BY d) AS closing
      FROM prod pr CROSS JOIN generate_series(greatest(p_as_of - 89, pr.first_day), p_as_of, interval '1 day') d
      LEFT JOIN ev ON ev.product_id = pr.product_id AND ev.day = d::date),
  flag AS (
    SELECT b.product_id, b.day, b.closing,
           coalesce(lag(b.closing) OVER (PARTITION BY b.product_id ORDER BY b.day), b.opening) <= 0 AND b.closing <= 0 AS out
      FROM bal b),
  sold AS (
    SELECT it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(it.quantity) AS units, sum(it.net_profit) AS np
      FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
     WHERE i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1)
     GROUP BY 1, 2),
  per AS (
    SELECT f.product_id, count(*) FILTER (WHERE f.out)::integer AS out_days, count(*) FILTER (WHERE NOT f.out)::integer AS in_days,
           min(f.closing) AS min_bal, coalesce(sum(s.units) FILTER (WHERE NOT f.out), 0) AS units_in,
           coalesce(sum(s.units), 0) AS units_all, coalesce(sum(s.np), 0) AS np_all,
           coalesce(bool_or(f.out AND f.day = p_as_of), false) AS out_now, max(f.day) FILTER (WHERE f.out) AS last_out
      FROM flag f LEFT JOIN sold s ON s.product_id = f.product_id AND s.day = f.day GROUP BY 1),
  u AS (
    SELECT per.*, CASE WHEN per.units_all > 0 AND per.np_all > 0 THEN per.np_all / per.units_all
                       WHEN p.cost_price > 0 THEN greatest(p.sale_price - p.cost_price, 0) ELSE 0 END AS up
      FROM per JOIN public.products p ON p.id = per.product_id
     WHERE per.min_bal >= 0 AND per.out_days >= 1 AND per.in_days >= 14 AND per.units_in >= 3)
  SELECT u.product_id, u.out_days, u.in_days, u.units_in, round(u.units_in / u.in_days, 3), round(u.up),
         round(u.out_days * u.units_in / u.in_days * u.up), u.out_now, u.last_out
    FROM u WHERE u.up > 0
$function$;
REVOKE ALL ON FUNCTION app.stockout_losses(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.stockout_losses(date) TO authenticated, app_worker, app_definer;

CREATE FUNCTION public.stockout_report(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش این گزارش را می‌بینند.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT jsonb_build_object('as_of', p_as_of, 'lost_90', coalesce(sum(x.lost_profit), 0), 'products', count(*),
      'out_now', count(*) FILTER (WHERE x.out_now),
      'rule', 'products whose stock is tracked (a receipt recorded, never below zero in 90 days): days out all day × units a day on in-stock days × profit a unit (its own invoices, else price − cost)',
      'items', coalesce(jsonb_agg(jsonb_build_object('product', p.name, 'sku', p.sku, 'out_days', x.out_days, 'in_days', x.in_days,
                 'velocity', x.velocity, 'unit_profit', x.unit_profit, 'lost', x.lost_profit, 'out_now', x.out_now, 'last_out', x.last_out)
               ORDER BY x.lost_profit DESC), '[]'::jsonb))
    FROM app.stockout_losses(p_as_of) x JOIN public.products p ON p.id = x.product_id);
END
$function$;
GRANT EXECUTE ON FUNCTION public.stockout_report(date) TO authenticated;

-- 2. Success cards
CREATE TABLE public.success_cards (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  goal_id     uuid NOT NULL REFERENCES public.profit_goals (id),
  code        text NOT NULL DEFAULT app.random_code10() CHECK (code ~ '^[0-9A-Za-z]{10}$'),
  show_name   boolean NOT NULL DEFAULT false,
  payload     jsonb NOT NULL,
  created_by  uuid,
  created_at  timestamptz NOT NULL DEFAULT now(),
  revoked_at  timestamptz,
  CONSTRAINT success_cards_goal_unique UNIQUE (goal_id),
  CONSTRAINT success_cards_code_unique UNIQUE (code)
);
COMMENT ON TABLE public.success_cards IS 'a reached goal shared on a public page by its owner (0197): percentages only, a snapshot, revocable';
CREATE INDEX idx_success_cards_seller ON public.success_cards (seller_id, created_at);
ALTER TABLE public.success_cards ENABLE ROW LEVEL SECURITY;
CREATE POLICY success_cards_owner_select ON public.success_cards FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY success_cards_definer_tenant ON public.success_cards FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.success_cards FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.success_cards TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.success_cards TO app_definer;
CREATE TRIGGER success_cards_enforce_seller_id BEFORE INSERT OR UPDATE ON public.success_cards
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER zz_success_cards_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.success_cards
  FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();

-- the goals a card can be made of: ended, reached on valid completed invoices; with the card if there is one (owner)
CREATE FUNCTION public.success_card_candidates(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه کارنامه موفقیت می‌سازد.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('goal_id', g.id, 'horizon', g.horizon_months, 'start', g.month_start, 'end', g.month_end,
             'target', g.target_profit, 'actual', round(a.actual), 'achieved_pct', round(a.actual / g.target_profit * 100, 1),
             'growth_pct', CASE WHEN g.baseline > 0 THEN round((a.actual / g.baseline - 1) * 100, 1) END,
             'card', (SELECT jsonb_build_object('code', c.code, 'show_name', c.show_name, 'revoked', c.revoked_at IS NOT NULL) FROM public.success_cards c WHERE c.goal_id = g.id))
           ORDER BY g.month_end DESC), '[]'::jsonb)
    FROM public.profit_goals g
    CROSS JOIN LATERAL (SELECT coalesce(sum(i.net_profit), 0) AS actual FROM public.v_valid_invoices i
                         WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1)) a
   WHERE g.month_end < p_as_of AND g.target_profit > 0 AND a.actual >= g.target_profit);
END
$function$;
GRANT EXECUTE ON FUNCTION public.success_card_candidates(date) TO authenticated;

-- make (or bring back) the card of a reached goal: the numbers checked here, kept as they are
CREATE FUNCTION public.create_success_card(p_goal uuid, p_show_name boolean)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); g public.profit_goals%ROWTYPE; v_actual numeric; v_payload jsonb; v_code text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه کارنامه موفقیت می‌سازد.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO g FROM public.profit_goals WHERE id = p_goal AND seller_id = v_seller;
  IF NOT FOUND OR g.month_end >= (now() AT TIME ZONE app.business_tz())::date OR coalesce(g.target_profit, 0) <= 0 THEN
    RAISE EXCEPTION 'کارنامه فقط برای دوره‌ای ساخته می‌شود که تمام شده است.' USING ERRCODE = '22023';
  END IF;
  SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
   WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1);
  IF v_actual < g.target_profit THEN RAISE EXCEPTION 'این هدف نرسیده است؛ کارنامه فقط برای هدف رسیده ساخته می‌شود.' USING ERRCODE = '22023'; END IF;
  v_payload := jsonb_build_object('horizon', g.horizon_months, 'start', g.month_start, 'end', g.month_end,
    'achieved_pct', round(v_actual / g.target_profit * 100, 1),
    'growth_pct', CASE WHEN g.baseline > 0 THEN round((v_actual / g.baseline - 1) * 100, 1) END,
    'industry', (SELECT b.industry_key FROM public.business_profiles b WHERE b.seller_id = v_seller),
    'store', CASE WHEN p_show_name THEN (SELECT s.name FROM public.sellers s WHERE s.id = v_seller) END,
    'rule', 'valid completed invoices of the period; growth = actual ÷ the store''s trend for the period (set with the goal) − 1');
  INSERT INTO public.success_cards (seller_id, goal_id, show_name, payload, created_by)
  VALUES (v_seller, g.id, coalesce(p_show_name, false), v_payload, app.current_user_id())
  ON CONFLICT (goal_id) DO UPDATE SET show_name = EXCLUDED.show_name, payload = EXCLUDED.payload, revoked_at = NULL
  RETURNING code INTO v_code;
  PERFORM app.audit_append(v_seller, 'goal.success_card', 'profit_goal', g.id, NULL, jsonb_build_object('code', v_code, 'show_name', coalesce(p_show_name, false)));
  RETURN v_code;
END
$function$;
ALTER FUNCTION public.create_success_card(uuid, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.create_success_card(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_success_card(uuid, boolean) TO authenticated;

CREATE FUNCTION public.revoke_success_card(p_code text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_goal uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه کارنامه را برمی‌دارد.' USING ERRCODE = '42501'; END IF;
  UPDATE public.success_cards SET revoked_at = now() WHERE seller_id = v_seller AND code = p_code AND revoked_at IS NULL RETURNING goal_id INTO v_goal;
  IF v_goal IS NOT NULL THEN PERFORM app.audit_append(v_seller, 'goal.success_card_revoked', 'profit_goal', v_goal, NULL, jsonb_build_object('code', p_code)); END IF;
END
$function$;
ALTER FUNCTION public.revoke_success_card(text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.revoke_success_card(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_success_card(text) TO authenticated;

-- the public page, by code only (system path, app_public_actions): the snapshot of a card not revoked
CREATE FUNCTION public.success_card_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT c.payload || jsonb_build_object('code', c.code, 'made', c.created_at)
    FROM public.success_cards c JOIN public.sellers s ON s.id = c.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND c.code = p_code AND c.revoked_at IS NULL AND s.status = 'active'
$function$;
REVOKE ALL ON FUNCTION public.success_card_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.success_card_page(text) TO app_public_actions;

-- 0138's referrals: a store that signs up from a card counts as brought by the card's store
ALTER TABLE public.store_referrals DROP CONSTRAINT store_referrals_source_check,
  ADD CONSTRAINT store_referrals_source_check CHECK (source IN ('s', 'g', 'i', 'p', 'm', 'f', 'w'));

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

CREATE OR REPLACE FUNCTION public.goal_scorecard(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_from date := p_as_of - p_days + 1;
  h record; v_cr jsonb; v_ta jsonb;
  v_promise jsonb := '{}'; v_rows jsonb := '[]';
  x record;
BEGIN
  IF p_days NOT BETWEEN 7 AND 120 THEN RAISE EXCEPTION 'days must be 7 to 120' USING ERRCODE = '22023'; END IF;
  -- the promise kept nearest to the start of the period (within a week)
  SELECT g.as_of, g.levers INTO h FROM public.goal_lever_history g
   WHERE g.as_of BETWEEN p_as_of - p_days - 7 AND p_as_of - p_days + 7
   ORDER BY abs(g.as_of - (p_as_of - p_days)), g.as_of LIMIT 1;
  IF FOUND THEN
    SELECT jsonb_object_agg(l ->> 'key', round((l ->> 'monthly')::numeric * p_days / 30 + (l ->> 'once')::numeric))
      INTO v_promise FROM jsonb_array_elements(h.levers) l;
  END IF;

  v_cr := public.call_results(p_days);
  v_ta := public.till_addon_results(p_days);

  FOR x IN
    WITH sb AS (
      SELECT CASE WHEN s.kind = 'manual_winback' THEN 'winback' WHEN s.kind = 'replenishment' THEN 'replenish'
                  WHEN s.kind = 'abandoned_cart' THEN 'carts' WHEN s.kind LIKE 'inquiry_%' THEN 'inquiries' ELSE 'campaigns' END AS key,
             sum(s.incremental_net_profit) FILTER (WHERE s.measured > 0) AS profit, sum(s.campaigns) AS uses, sum(s.measured) AS measured
        FROM public.action_scoreboard(p_days) s GROUP BY 1
    ), pc AS (
      SELECT CASE WHEN r.new_price > r.old_price THEN 'price' ELSE 'markdown' END AS key,
             sum(r.profit_effect_per_day * least(p_days, greatest(1, p_as_of - r.changed_at::date))) AS profit, count(*) AS uses
        FROM public.price_change_results(p_as_of) r
       WHERE r.changed_at >= app.day_start(v_from) AND r.changed_at < app.day_start(p_as_of + 1) AND r.new_price <> r.old_price
       GROUP BY 1
    ), acq AS (
      SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0) AS profit, count(DISTINCT g.customer_id) AS uses
        FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
        JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
         AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
       WHERE g.new_customer
    ), pre AS (   -- 0174: pre-order pick-ups in the period (the same number bought from the item's category around its arrival)
      SELECT coalesce(sum(pk.net_profit), 0) AS profit, count(*) FILTER (WHERE pk.picked_up) AS picked
        FROM app.preorder_pickups(p_as_of) pk
       WHERE pk.picked_up AND pk.bought_at >= app.day_start(v_from) AND pk.bought_at < app.day_start(p_as_of + 1)
    ), k(key) AS (
      VALUES ('calls'), ('winback'), ('till'), ('price'), ('replenish'), ('inquiries'), ('carts'), ('acquisition'), ('campaigns'),
             ('markdown'), ('preorders'), ('bundles'), ('wholesale'), ('leaks'), ('costs'), ('stockouts')   -- 0196: «خرید ارزان‌تر», 0197: stock-outs, not measured yet
    )
    SELECT k.key,
           CASE k.key
             WHEN 'calls' THEN (v_cr ->> 'net_profit')::numeric
             WHEN 'till' THEN (v_ta ->> 'net_profit')::numeric
             WHEN 'acquisition' THEN (SELECT round(profit) FROM acq)
             WHEN 'price' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'price')
             WHEN 'markdown' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'markdown')
             WHEN 'preorders' THEN (SELECT round(profit) FROM pre) WHEN 'bundles' THEN NULL WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL WHEN 'costs' THEN NULL WHEN 'stockouts' THEN NULL
             ELSE (SELECT round(profit) FROM sb WHERE sb.key = k.key) END AS realized,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN 'measured'
                WHEN k.key IN ('calls', 'till', 'price', 'markdown', 'acquisition', 'preorders') THEN 'observed' ELSE 'not_measured' END AS basis,
           CASE k.key
             WHEN 'calls' THEN coalesce((v_cr ->> 'calls')::integer, 0) + coalesce((v_cr ->> 'messages')::integer, 0)
             WHEN 'till' THEN coalesce((v_ta ->> 'shown')::integer, 0)
             WHEN 'acquisition' THEN (SELECT uses FROM acq)
             WHEN 'price' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'price'), 0)
             WHEN 'markdown' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'markdown'), 0)
             WHEN 'preorders' THEN (SELECT count(*) FROM public.preorder_reservations r
                                     WHERE r.created_at >= app.day_start(v_from) AND r.created_at < app.day_start(p_as_of + 1))
             WHEN 'bundles' THEN (SELECT count(*) FROM public.bundle_offers b WHERE b.status = 'approved'
                                   AND b.decided_at >= app.day_start(v_from) AND b.decided_at < app.day_start(p_as_of + 1))
             WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL WHEN 'costs' THEN NULL WHEN 'stockouts' THEN NULL
             ELSE coalesce((SELECT uses FROM sb WHERE sb.key = k.key), 0) END AS uses,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN (SELECT measured FROM sb WHERE sb.key = k.key) END AS measured
      FROM k
  LOOP
    v_rows := v_rows || jsonb_build_object('key', x.key, 'promised', v_promise -> x.key, 'realized', x.realized,
                                           'basis', x.basis, 'uses', x.uses, 'measured', x.measured);
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'days', p_days, 'from', v_from, 'promise_as_of', h.as_of, 'tools', v_rows,
    'rule', 'promised: the night''s promise kept nearest to the start (±7 days) × days/30, one-offs whole; realized: '
            || 'measured = incremental net profit against the control group; observed = the result without a control group; '
            || 'not_measured = no measure yet');
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer; u_ids uuid[]; u_gap numeric; u_n integer; u_val numeric; s_lost numeric; s_n integer; s_now integer; s_val numeric;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- 0196: buy cheaper — a product whose last purchase cost more than another supplier charged in 180 days (over 3%):
  -- (last cost − that supplier's cost) × units sold a month, half assumed recovered. One remedy per product, and this
  -- one first (it costs the customers nothing): such products are left out of the price tool and of the leaks below.
  -- The owner's books, through app.purchase_gaps (totals only): the same for the owner and the supporter.
  u_ids := '{}'; u_gap := 0; u_n := 0;
  IF app.sees_owner_views() THEN
    SELECT coalesce(array_agg(x.product_id), '{}'), coalesce(round(sum(x.monthly)), 0), count(*) INTO u_ids, u_gap, u_n FROM app.purchase_gaps(p_as_of) x;
  END IF;
  u_val := round(u_gap * 0.5);

  -- 0197: sales lost to empty shelves in 90 days (products whose stock is tracked), a month, half assumed recovered by
  -- reordering in time
  SELECT coalesce(sum(x.lost_profit), 0), count(*), count(*) FILTER (WHERE x.out_now) INTO s_lost, s_n, s_now FROM app.stockout_losses(p_as_of) x;
  s_val := round(s_lost / 3 * 0.5);

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0 AND NOT (product_id = ANY (u_ids));
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'inquiries')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'inquiries')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids)) AND NOT (p.id = ANY (u_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5),
    jsonb_build_object('key', 'costs', 'monthly', u_val, 'basis', CASE WHEN u_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', u_n, 'gap', u_gap, 'rate', 0.5),
    jsonb_build_object('key', 'stockouts', 'monthly', s_val, 'basis', CASE WHEN s_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', s_n, 'out_now', s_now, 'lost_90', s_lost, 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val + u_val + s_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.success_cards) OR EXISTS (SELECT 1 FROM public.store_referrals WHERE source = 'w'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'success cards or card referrals exist: rerun with --allow-data-loss to drop them';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer; u_ids uuid[]; u_gap numeric; u_n integer; u_val numeric;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- 0196: buy cheaper — a product whose last purchase cost more than another supplier charged in 180 days (over 3%):
  -- (last cost − that supplier's cost) × units sold a month, half assumed recovered. One remedy per product, and this
  -- one first (it costs the customers nothing): such products are left out of the price tool and of the leaks below.
  -- The owner's books, through app.purchase_gaps (totals only): the same for the owner and the supporter.
  u_ids := '{}'; u_gap := 0; u_n := 0;
  IF app.sees_owner_views() THEN
    SELECT coalesce(array_agg(x.product_id), '{}'), coalesce(round(sum(x.monthly)), 0), count(*) INTO u_ids, u_gap, u_n FROM app.purchase_gaps(p_as_of) x;
  END IF;
  u_val := round(u_gap * 0.5);

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0 AND NOT (product_id = ANY (u_ids));
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'inquiries')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'inquiries')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids)) AND NOT (p.id = ANY (u_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5),
    jsonb_build_object('key', 'costs', 'monthly', u_val, 'basis', CASE WHEN u_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', u_n, 'gap', u_gap, 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val + u_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_scorecard(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_from date := p_as_of - p_days + 1;
  h record; v_cr jsonb; v_ta jsonb;
  v_promise jsonb := '{}'; v_rows jsonb := '[]';
  x record;
BEGIN
  IF p_days NOT BETWEEN 7 AND 120 THEN RAISE EXCEPTION 'days must be 7 to 120' USING ERRCODE = '22023'; END IF;
  -- the promise kept nearest to the start of the period (within a week)
  SELECT g.as_of, g.levers INTO h FROM public.goal_lever_history g
   WHERE g.as_of BETWEEN p_as_of - p_days - 7 AND p_as_of - p_days + 7
   ORDER BY abs(g.as_of - (p_as_of - p_days)), g.as_of LIMIT 1;
  IF FOUND THEN
    SELECT jsonb_object_agg(l ->> 'key', round((l ->> 'monthly')::numeric * p_days / 30 + (l ->> 'once')::numeric))
      INTO v_promise FROM jsonb_array_elements(h.levers) l;
  END IF;

  v_cr := public.call_results(p_days);
  v_ta := public.till_addon_results(p_days);

  FOR x IN
    WITH sb AS (
      SELECT CASE WHEN s.kind = 'manual_winback' THEN 'winback' WHEN s.kind = 'replenishment' THEN 'replenish'
                  WHEN s.kind = 'abandoned_cart' THEN 'carts' WHEN s.kind LIKE 'inquiry_%' THEN 'inquiries' ELSE 'campaigns' END AS key,
             sum(s.incremental_net_profit) FILTER (WHERE s.measured > 0) AS profit, sum(s.campaigns) AS uses, sum(s.measured) AS measured
        FROM public.action_scoreboard(p_days) s GROUP BY 1
    ), pc AS (
      SELECT CASE WHEN r.new_price > r.old_price THEN 'price' ELSE 'markdown' END AS key,
             sum(r.profit_effect_per_day * least(p_days, greatest(1, p_as_of - r.changed_at::date))) AS profit, count(*) AS uses
        FROM public.price_change_results(p_as_of) r
       WHERE r.changed_at >= app.day_start(v_from) AND r.changed_at < app.day_start(p_as_of + 1) AND r.new_price <> r.old_price
       GROUP BY 1
    ), acq AS (
      SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0) AS profit, count(DISTINCT g.customer_id) AS uses
        FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
        JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
         AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
       WHERE g.new_customer
    ), pre AS (   -- 0174: pre-order pick-ups in the period (the same number bought from the item's category around its arrival)
      SELECT coalesce(sum(pk.net_profit), 0) AS profit, count(*) FILTER (WHERE pk.picked_up) AS picked
        FROM app.preorder_pickups(p_as_of) pk
       WHERE pk.picked_up AND pk.bought_at >= app.day_start(v_from) AND pk.bought_at < app.day_start(p_as_of + 1)
    ), k(key) AS (
      VALUES ('calls'), ('winback'), ('till'), ('price'), ('replenish'), ('inquiries'), ('carts'), ('acquisition'), ('campaigns'),
             ('markdown'), ('preorders'), ('bundles'), ('wholesale'), ('leaks'), ('costs')   -- 0196: «خرید ارزان‌تر», not measured yet
    )
    SELECT k.key,
           CASE k.key
             WHEN 'calls' THEN (v_cr ->> 'net_profit')::numeric
             WHEN 'till' THEN (v_ta ->> 'net_profit')::numeric
             WHEN 'acquisition' THEN (SELECT round(profit) FROM acq)
             WHEN 'price' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'price')
             WHEN 'markdown' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'markdown')
             WHEN 'preorders' THEN (SELECT round(profit) FROM pre) WHEN 'bundles' THEN NULL WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL WHEN 'costs' THEN NULL
             ELSE (SELECT round(profit) FROM sb WHERE sb.key = k.key) END AS realized,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN 'measured'
                WHEN k.key IN ('calls', 'till', 'price', 'markdown', 'acquisition', 'preorders') THEN 'observed' ELSE 'not_measured' END AS basis,
           CASE k.key
             WHEN 'calls' THEN coalesce((v_cr ->> 'calls')::integer, 0) + coalesce((v_cr ->> 'messages')::integer, 0)
             WHEN 'till' THEN coalesce((v_ta ->> 'shown')::integer, 0)
             WHEN 'acquisition' THEN (SELECT uses FROM acq)
             WHEN 'price' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'price'), 0)
             WHEN 'markdown' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'markdown'), 0)
             WHEN 'preorders' THEN (SELECT count(*) FROM public.preorder_reservations r
                                     WHERE r.created_at >= app.day_start(v_from) AND r.created_at < app.day_start(p_as_of + 1))
             WHEN 'bundles' THEN (SELECT count(*) FROM public.bundle_offers b WHERE b.status = 'approved'
                                   AND b.decided_at >= app.day_start(v_from) AND b.decided_at < app.day_start(p_as_of + 1))
             WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL WHEN 'costs' THEN NULL
             ELSE coalesce((SELECT uses FROM sb WHERE sb.key = k.key), 0) END AS uses,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN (SELECT measured FROM sb WHERE sb.key = k.key) END AS measured
      FROM k
  LOOP
    v_rows := v_rows || jsonb_build_object('key', x.key, 'promised', v_promise -> x.key, 'realized', x.realized,
                                           'basis', x.basis, 'uses', x.uses, 'measured', x.measured);
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'days', p_days, 'from', v_from, 'promise_as_of', h.as_of, 'tools', v_rows,
    'rule', 'promised: the night''s promise kept nearest to the start (±7 days) × days/30, one-offs whole; realized: '
            || 'measured = incremental net profit against the control group; observed = the result without a control group; '
            || 'not_measured = no measure yet');
END
$function$;

CREATE OR REPLACE FUNCTION public.record_store_referral(p_kind text, p_code text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_user uuid := app.current_user_id(); v_ref uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RETURN 'not_owner'; END IF;
  IF p_kind NOT IN ('s', 'g', 'i', 'p', 'm', 'f') OR p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' THEN RETURN 'invalid'; END IF;
  IF (SELECT created_at FROM public.sellers WHERE id = v_seller) < now() - interval '2 days' THEN RETURN 'too_late'; END IF;
  IF EXISTS (SELECT 1 FROM public.store_referrals WHERE referred_seller_id = v_seller) THEN RETURN 'already'; END IF;
  IF EXISTS (SELECT 1 FROM public.billing_payments WHERE seller_id = v_seller AND status = 'paid') THEN RETURN 'too_late'; END IF;
  v_ref := CASE p_kind
    WHEN 's' THEN (SELECT id FROM public.sellers WHERE ref_code = p_code)
    WHEN 'g' THEN (SELECT seller_id FROM public.gift_links WHERE code = p_code)
    WHEN 'i' THEN (SELECT seller_id FROM public.receipt_requests WHERE code = p_code)
    WHEN 'p' THEN (SELECT seller_id FROM public.preorders WHERE code = p_code)
    WHEN 'm' THEN (SELECT seller_id FROM public.customers WHERE page_code = p_code)
    WHEN 'f' THEN (SELECT seller_id FROM public.feedback_requests WHERE code = p_code) END;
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

DELETE FROM public.store_referrals WHERE source = 'w';
ALTER TABLE public.store_referrals DROP CONSTRAINT store_referrals_source_check,
  ADD CONSTRAINT store_referrals_source_check CHECK (source IN ('s', 'g', 'i', 'p', 'm', 'f'));
DROP FUNCTION IF EXISTS public.success_card_page(text);
DROP FUNCTION IF EXISTS public.revoke_success_card(text);
DROP FUNCTION IF EXISTS public.create_success_card(uuid, boolean);
DROP FUNCTION IF EXISTS public.success_card_candidates(date);
DROP TABLE IF EXISTS public.success_cards;
DROP FUNCTION IF EXISTS public.stockout_report(date);
DROP FUNCTION IF EXISTS app.stockout_losses(date);
