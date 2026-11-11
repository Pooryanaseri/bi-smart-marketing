-- =============================================================================
-- 20261005000173_goal_scorecard
-- «کارنامه هدف»: per tool of the profit goal, what it promised, what it really
-- brought and how often it was used — so the plan can be judged by results.
-- - goal_lever_history: per store and night, each tool's promise (key, monthly,
--   once, basis) as public.goal_levers gave it. RLS: a member reads the
--   store's rows; written only by public.keep_goal_levers (app_definer).
-- - public.keep_goal_levers(as_of): the nightly reports job stores the night's
--   promises (idempotent per night; history older than 400 days dropped).
--   The leaks tool is the owner's: the job has no owner's claim, so it is not
--   kept (its promise is today's on the page).
-- - public.goal_scorecard(as_of, days): per tool, over the last `days`:
--   promised = the promise kept nearest to as_of − days (±7 days), × days/30
--   (one-offs as they were), NULL until there is history;
--   realized, by the strongest measure there is (GR-09):
--     measured against a control group (action_scoreboard, by kind):
--       winback (manual win-back), replenish (replenishment), carts
--       (abandoned_cart), inquiries (inquiry_*), campaigns (every other kind);
--     observed, no control group: calls (call_results), till (till_addon_
--       results), price / markdown (price_change_results: rises / cuts in the
--       period, profit effect per day × days since the change), acquisition
--       (new customers from gift links: their net profit after commission);
--     not measured yet: preorders, bundles, wholesale, leaks (NULL);
--   uses = how often the tool was used in the period.
-- Down: drops the function, the keeper and the table (history only).
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.goal_lever_history (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  as_of       date NOT NULL,
  levers      jsonb NOT NULL CONSTRAINT goal_lever_history_levers_check CHECK (jsonb_typeof(levers) = 'array'),
  computed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, as_of)
);
COMMENT ON TABLE public.goal_lever_history IS 'each night''s promise of every profit-goal tool (0173), for the goal scorecard';
ALTER TABLE public.goal_lever_history ENABLE ROW LEVEL SECURITY;
CREATE POLICY goal_lever_history_tenant_select ON public.goal_lever_history FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY goal_lever_history_definer_tenant ON public.goal_lever_history FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.goal_lever_history FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.goal_lever_history TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.goal_lever_history TO app_definer;
CREATE INDEX idx_goal_lever_history_seller_as_of ON public.goal_lever_history (seller_id, as_of DESC);

CREATE FUNCTION public.keep_goal_levers(p_as_of date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_levers jsonb;
BEGIN
  IF coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'only the scheduled worker keeps the goal history' USING ERRCODE = '42501';
  END IF;
  SELECT jsonb_agg(jsonb_build_object('key', x ->> 'key', 'monthly', (x ->> 'monthly')::numeric,
                                      'once', coalesce((x ->> 'once')::numeric, 0), 'basis', x ->> 'basis'))
    INTO v_levers
    FROM jsonb_array_elements(public.goal_levers(p_as_of) -> 'levers') x
   WHERE x ->> 'key' <> 'leaks';                                  -- the owner's tool (no owner's claim here)
  INSERT INTO public.goal_lever_history (seller_id, as_of, levers) VALUES (v_seller, p_as_of, coalesce(v_levers, '[]'))
  ON CONFLICT (seller_id, as_of) DO UPDATE SET levers = EXCLUDED.levers, computed_at = now();
  DELETE FROM public.goal_lever_history WHERE seller_id = v_seller AND as_of < p_as_of - 400;
  RETURN jsonb_array_length(coalesce(v_levers, '[]'));
END
$function$;
ALTER FUNCTION public.keep_goal_levers(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.keep_goal_levers(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.keep_goal_levers(date) TO app_worker;

CREATE FUNCTION public.goal_scorecard(p_as_of date, p_days integer DEFAULT 30)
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
    ), k(key) AS (
      VALUES ('calls'), ('winback'), ('till'), ('price'), ('replenish'), ('inquiries'), ('carts'), ('acquisition'), ('campaigns'),
             ('markdown'), ('preorders'), ('bundles'), ('wholesale'), ('leaks')
    )
    SELECT k.key,
           CASE k.key
             WHEN 'calls' THEN (v_cr ->> 'net_profit')::numeric
             WHEN 'till' THEN (v_ta ->> 'net_profit')::numeric
             WHEN 'acquisition' THEN (SELECT round(profit) FROM acq)
             WHEN 'price' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'price')
             WHEN 'markdown' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'markdown')
             WHEN 'preorders' THEN NULL WHEN 'bundles' THEN NULL WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL
             ELSE (SELECT round(profit) FROM sb WHERE sb.key = k.key) END AS realized,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN 'measured'
                WHEN k.key IN ('calls', 'till', 'price', 'markdown', 'acquisition') THEN 'observed' ELSE 'not_measured' END AS basis,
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
             WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL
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
REVOKE ALL ON FUNCTION public.goal_scorecard(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_scorecard(date, integer) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.goal_lever_history) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'goal history exists; revert with --allow-data-loss to drop it';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.goal_scorecard(date, integer);
DROP FUNCTION IF EXISTS public.keep_goal_levers(date);
DROP TABLE IF EXISTS public.goal_lever_history;
