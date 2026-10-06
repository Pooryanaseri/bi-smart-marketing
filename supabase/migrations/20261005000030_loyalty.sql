-- =============================================================================
-- 20261005000030_loyalty
-- Phase 3 (part 2): Loyalty engine (PDF §3 Loyalty Accounts, §12 Loyalty:
-- points, tiers, thresholds, benefits, early access, free shipping, gift wrap,
-- points expiry, tier expiry, upgrade notification; §20 GET /loyalty/*).
--
-- loyalty_programs   one row per seller (rules); defaults created on demand
-- loyalty_tiers      per seller: code, name, min_points, benefits (jsonb:
--                    points_multiplier, early_access, free_shipping, gift_wrap)
-- loyalty_accounts   PDF columns: points_balance, lifetime_points, tier,
--                    tier_expires_at
-- loyalty_transactions append-only ledger (earn / redeem / expire / reverse),
--                    idempotency_key unique per seller; an earn row is a lot
--                    with remaining_points and expires_at
--
-- public.accrue_loyalty(as_of)  nightly, worker only, idempotent:
--   1. earn: valid completed invoices (GR-08) older than return_hold_days, one
--      earn per invoice: floor((total - wallet money) / toman_per_point x the
--      tier's points_multiplier); valid points_valid_days from the purchase
--   2. reverse: an invoice that earned points and is no longer a valid
--      completed one (returned, cancelled ...) loses what is left of its lot
--   3. expire lots past expires_at
--   4. tier = highest min_points <= points earned (and kept) on purchases in
--      the last tier_window_days. Upgrade at once (tier_expires_at = as_of +
--      tier_valid_days); downgrade only after tier_expires_at.
--      An upgrade creates an approved low-risk 'loyalty_upgrade' suggestion
--      (SMS consent only) that runs through the campaign gates like any other.
-- public.loyalty_redeem(customer, points, key): any member; FIFO over lots;
--   the points become wallet credit (point_value_toman each), so the cost is in
--   net profit through the wallet (0026). Owner sets program and tiers (RLS).
-- Down: refused while loyalty transactions exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.loyalty_programs (
  seller_id          uuid PRIMARY KEY REFERENCES public.sellers (id),
  enabled            boolean NOT NULL DEFAULT true,
  toman_per_point    numeric(14, 2) NOT NULL DEFAULT 10000 CHECK (toman_per_point > 0),
  point_value_toman  numeric(14, 2) NOT NULL DEFAULT 100 CHECK (point_value_toman >= 0),
  min_redeem_points  integer NOT NULL DEFAULT 100 CHECK (min_redeem_points > 0),
  points_valid_days  integer NOT NULL DEFAULT 365 CHECK (points_valid_days BETWEEN 30 AND 1095),
  tier_window_days   integer NOT NULL DEFAULT 365 CHECK (tier_window_days BETWEEN 30 AND 1095),
  tier_valid_days    integer NOT NULL DEFAULT 365 CHECK (tier_valid_days BETWEEN 30 AND 1095),
  return_hold_days   integer NOT NULL DEFAULT 14 CHECK (return_hold_days BETWEEN 0 AND 90),
  updated_at         timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.loyalty_tiers (
  id         uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  code       text NOT NULL CHECK (code ~ '^[a-z][a-z0-9_]{1,30}$'),
  name       text NOT NULL CHECK (length(btrim(name)) > 0),
  min_points integer NOT NULL CHECK (min_points >= 0),
  benefits   jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT loyalty_tiers_code_unique UNIQUE (seller_id, code),
  CONSTRAINT loyalty_tiers_threshold_unique UNIQUE (seller_id, min_points),
  CONSTRAINT loyalty_tiers_multiplier CHECK (coalesce((benefits ->> 'points_multiplier')::numeric, 1) BETWEEN 1 AND 3)
);
CREATE INDEX idx_loyalty_tiers_seller_points ON public.loyalty_tiers (seller_id, min_points);

CREATE TABLE public.loyalty_accounts (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  customer_id     uuid NOT NULL,
  points_balance  integer NOT NULL DEFAULT 0 CHECK (points_balance >= 0),
  lifetime_points integer NOT NULL DEFAULT 0 CHECK (lifetime_points >= 0),
  tier            text,
  tier_expires_at timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT loyalty_accounts_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT loyalty_accounts_one_per_customer UNIQUE (seller_id, customer_id),
  CONSTRAINT loyalty_accounts_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT loyalty_accounts_tier_fk FOREIGN KEY (seller_id, tier) REFERENCES public.loyalty_tiers (seller_id, code)
);
CREATE INDEX idx_loyalty_accounts_seller_created ON public.loyalty_accounts (seller_id, created_at);

CREATE TABLE public.loyalty_transactions (
  id                 uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seq                bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
  seller_id          uuid NOT NULL REFERENCES public.sellers (id),
  loyalty_account_id uuid NOT NULL,
  transaction_type   text NOT NULL CHECK (transaction_type IN ('earn', 'redeem', 'expire', 'reverse')),
  direction          smallint NOT NULL CHECK (direction IN (-1, 1)),
  points             integer NOT NULL CHECK (points > 0),
  balance_after      integer NOT NULL CHECK (balance_after >= 0),
  remaining_points   integer,
  expires_at         timestamptz,
  source_entity_type text NOT NULL CHECK (source_entity_type IN ('invoice', 'redemption', 'system')),
  source_entity_id   uuid,
  earned_at          timestamptz,
  reason             text NOT NULL CHECK (length(btrim(reason)) >= 3),
  idempotency_key    text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  actor              uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT loyalty_transactions_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT loyalty_transactions_account_fk FOREIGN KEY (seller_id, loyalty_account_id) REFERENCES public.loyalty_accounts (seller_id, id),
  CONSTRAINT loyalty_transactions_direction CHECK ((transaction_type = 'earn') = (direction = 1)),
  CONSTRAINT loyalty_transactions_lot CHECK ((transaction_type = 'earn') = (remaining_points IS NOT NULL)
    AND (remaining_points IS NULL OR remaining_points BETWEEN 0 AND points))
);
CREATE INDEX idx_loyalty_transactions_seller_account ON public.loyalty_transactions (seller_id, loyalty_account_id, seq DESC);
CREATE INDEX idx_loyalty_transactions_open_lots ON public.loyalty_transactions (seller_id, expires_at)
  WHERE transaction_type = 'earn' AND remaining_points > 0;
CREATE INDEX idx_loyalty_transactions_source ON public.loyalty_transactions (seller_id, source_entity_id) WHERE source_entity_id IS NOT NULL;

-- RLS: members read; the owner sets program and tiers; ledger and accounts only through functions
ALTER TABLE public.loyalty_programs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.loyalty_tiers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.loyalty_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.loyalty_transactions ENABLE ROW LEVEL SECURITY;
CREATE POLICY loyalty_programs_tenant_select ON public.loyalty_programs FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_programs_owner_write ON public.loyalty_programs FOR ALL TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY loyalty_tiers_tenant_select ON public.loyalty_tiers FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_tiers_owner_write ON public.loyalty_tiers FOR ALL TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY loyalty_accounts_tenant_select ON public.loyalty_accounts FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_transactions_tenant_select ON public.loyalty_transactions FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_programs_definer_tenant ON public.loyalty_programs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_tiers_definer_tenant ON public.loyalty_tiers FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_accounts_definer_tenant ON public.loyalty_accounts FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY loyalty_transactions_definer_tenant ON public.loyalty_transactions FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER loyalty_programs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.loyalty_programs FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER loyalty_tiers_enforce_seller_id BEFORE INSERT OR UPDATE ON public.loyalty_tiers FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER loyalty_accounts_enforce_seller_id BEFORE INSERT OR UPDATE ON public.loyalty_accounts FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER loyalty_transactions_enforce_seller_id BEFORE INSERT OR UPDATE ON public.loyalty_transactions FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER loyalty_programs_touch_updated_at BEFORE UPDATE ON public.loyalty_programs FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER loyalty_accounts_touch_updated_at BEFORE UPDATE ON public.loyalty_accounts FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
REVOKE ALL ON public.loyalty_programs, public.loyalty_tiers, public.loyalty_accounts, public.loyalty_transactions FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.loyalty_programs, public.loyalty_tiers TO authenticated;
GRANT SELECT ON public.loyalty_accounts, public.loyalty_transactions TO authenticated;
GRANT SELECT, INSERT ON public.loyalty_programs, public.loyalty_tiers, public.loyalty_accounts, public.loyalty_transactions TO app_definer;
GRANT UPDATE (points_balance, lifetime_points, tier, tier_expires_at) ON public.loyalty_accounts TO app_definer;
GRANT UPDATE (remaining_points) ON public.loyalty_transactions TO app_definer;

CREATE FUNCTION app.loyalty_ledger_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'the loyalty ledger is append-only' USING ERRCODE = '42501';
  END IF;
  IF (to_jsonb(NEW) - 'remaining_points') IS DISTINCT FROM (to_jsonb(OLD) - 'remaining_points') THEN
    RAISE EXCEPTION 'a loyalty transaction cannot be changed' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER loyalty_transactions_append_only BEFORE UPDATE OR DELETE ON public.loyalty_transactions
  FOR EACH ROW EXECUTE FUNCTION app.loyalty_ledger_guard();
CREATE TRIGGER loyalty_transactions_no_truncate BEFORE TRUNCATE ON public.loyalty_transactions
  FOR EACH STATEMENT EXECUTE FUNCTION app.loyalty_ledger_guard();
CREATE TRIGGER loyalty_transactions_audit AFTER INSERT ON public.loyalty_transactions
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('loyalty', 'seller_id', 'loyalty_account_id,transaction_type,points,balance_after,source_entity_type,source_entity_id,reason,actor');
CREATE TRIGGER loyalty_accounts_audit AFTER UPDATE ON public.loyalty_accounts
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('loyalty_account', 'seller_id', 'tier,tier_expires_at');
CREATE TRIGGER loyalty_tiers_audit AFTER INSERT OR UPDATE OR DELETE ON public.loyalty_tiers
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('loyalty_tier', 'seller_id', 'code,name,min_points,benefits');
CREATE TRIGGER loyalty_programs_audit AFTER INSERT OR UPDATE ON public.loyalty_programs
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('loyalty_program', 'seller_id', 'enabled,toman_per_point,point_value_toman,min_redeem_points,points_valid_days,tier_window_days,tier_valid_days,return_hold_days');

/** The seller's program, with default tiers, created on first use. */
CREATE FUNCTION app.loyalty_program(p_seller uuid)
RETURNS public.loyalty_programs
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  p public.loyalty_programs%ROWTYPE;
BEGIN
  INSERT INTO public.loyalty_programs (seller_id) VALUES (p_seller) ON CONFLICT (seller_id) DO NOTHING;
  IF NOT EXISTS (SELECT 1 FROM public.loyalty_tiers WHERE seller_id = p_seller) THEN
    INSERT INTO public.loyalty_tiers (seller_id, code, name, min_points, benefits) VALUES
      (p_seller, 'bronze', 'برنزی', 0, '{"points_multiplier": 1}'),
      (p_seller, 'silver', 'نقره‌ای', 1500, '{"points_multiplier": 1.1, "early_access": true}'),
      (p_seller, 'gold', 'طلایی', 5000, '{"points_multiplier": 1.25, "early_access": true, "free_shipping": true, "gift_wrap": true}');
  END IF;
  SELECT * INTO p FROM public.loyalty_programs WHERE seller_id = p_seller;
  RETURN p;
END
$$;

CREATE FUNCTION app.loyalty_account_for_update(p_seller uuid, p_customer uuid)
RETURNS public.loyalty_accounts
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  a public.loyalty_accounts%ROWTYPE;
BEGIN
  INSERT INTO public.loyalty_accounts (seller_id, customer_id) VALUES (p_seller, p_customer) ON CONFLICT (seller_id, customer_id) DO NOTHING;
  SELECT * INTO a FROM public.loyalty_accounts WHERE seller_id = p_seller AND customer_id = p_customer FOR UPDATE;
  RETURN a;
END
$$;

CREATE FUNCTION public.accrue_loyalty(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.loyalty_programs%ROWTYPE;
  v_day     timestamptz := app.day_start(p_as_of);
  v_store   text;
  a         public.loyalty_accounts%ROWTYPE;
  r         record;
  v_bal     integer;
  v_pts     integer;
  v_earned  integer := 0;  v_reversed integer := 0;  v_expired integer := 0;  v_up integer := 0;  v_down integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RETURN jsonb_build_object('enabled', false); END IF;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- 1. earn: valid completed invoices past the return hold, once each
  FOR r IN
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
    ORDER BY i.purchased_at, i.id
  LOOP
    a := app.loyalty_account_for_update(v_seller, r.customer_id);
    v_pts := floor(r.paid / pg.toman_per_point
                   * coalesce((SELECT (lt.benefits ->> 'points_multiplier')::numeric FROM public.loyalty_tiers lt
                                WHERE lt.seller_id = v_seller AND lt.code = a.tier), 1));
    CONTINUE WHEN v_pts <= 0;
    UPDATE public.loyalty_accounts SET points_balance = points_balance + v_pts, lifetime_points = lifetime_points + v_pts
     WHERE id = a.id RETURNING points_balance INTO v_bal;
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
    VALUES (v_seller, a.id, 'earn', 1, v_pts, v_bal, v_pts, r.purchased_at + make_interval(days => pg.points_valid_days),
            'invoice', r.id, r.purchased_at, 'امتیاز خرید', 'earn:invoice:' || r.id);
    v_earned := v_earned + 1;
  END LOOP;

  -- 2. reverse: an invoice that earned and is no longer a valid completed one
  FOR r IN
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.source_entity_id
    FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice'
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions x WHERE x.seller_id = v_seller AND x.idempotency_key = 'reverse:invoice:' || t.source_entity_id)
    FOR UPDATE
  LOOP
    IF r.remaining_points > 0 THEN
      PERFORM 1 FROM public.loyalty_accounts WHERE id = r.loyalty_account_id FOR UPDATE;
      UPDATE public.loyalty_accounts SET points_balance = points_balance - r.remaining_points WHERE id = r.loyalty_account_id RETURNING points_balance INTO v_bal;
      UPDATE public.loyalty_transactions SET remaining_points = 0 WHERE id = r.id;
      INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
        source_entity_type, source_entity_id, reason, idempotency_key)
      VALUES (v_seller, r.loyalty_account_id, 'reverse', -1, r.remaining_points, v_bal, 'invoice', r.source_entity_id,
              'برگشت امتیاز فاکتور مرجوعی یا لغوشده', 'reverse:invoice:' || r.source_entity_id);
      v_reversed := v_reversed + 1;
    END IF;
  END LOOP;

  -- 3. expire lots
  FOR r IN
    SELECT t.id, t.loyalty_account_id, t.remaining_points FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day
    ORDER BY t.seq FOR UPDATE
  LOOP
    PERFORM 1 FROM public.loyalty_accounts WHERE id = r.loyalty_account_id FOR UPDATE;
    UPDATE public.loyalty_accounts SET points_balance = points_balance - r.remaining_points WHERE id = r.loyalty_account_id RETURNING points_balance INTO v_bal;
    UPDATE public.loyalty_transactions SET remaining_points = 0 WHERE id = r.id;
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    VALUES (v_seller, r.loyalty_account_id, 'expire', -1, r.remaining_points, v_bal, 'system', r.id, 'انقضای امتیاز', 'expire:' || r.id);
    v_expired := v_expired + 1;
  END LOOP;

  -- 4. tiers: points earned (and not reversed) on purchases inside the window
  FOR r IN
    WITH q AS (
      SELECT la.id, la.customer_id, la.tier, la.tier_expires_at,
             coalesce((SELECT sum(t.points) FROM public.loyalty_transactions t
                        WHERE t.seller_id = v_seller AND t.loyalty_account_id = la.id AND t.transaction_type = 'earn'
                          AND t.earned_at >= v_day - make_interval(days => pg.tier_window_days) AND t.earned_at < v_day
                          AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions x WHERE x.seller_id = v_seller
                                           AND x.idempotency_key = 'reverse:invoice:' || t.source_entity_id)), 0) AS qualifying
      FROM public.loyalty_accounts la WHERE la.seller_id = v_seller
    )
    SELECT q.*, nt.code AS new_tier, nt.name AS new_name, nt.min_points AS new_min, nt.benefits AS new_benefits,
           ct.min_points AS cur_min
    FROM q
    CROSS JOIN LATERAL (SELECT * FROM public.loyalty_tiers lt WHERE lt.seller_id = v_seller AND lt.min_points <= q.qualifying
                         ORDER BY lt.min_points DESC LIMIT 1) nt
    LEFT JOIN public.loyalty_tiers ct ON ct.seller_id = v_seller AND ct.code = q.tier
    WHERE q.tier IS DISTINCT FROM nt.code
  LOOP
    IF r.tier IS NULL OR r.new_min > r.cur_min THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      IF r.tier IS NOT NULL THEN
        v_up := v_up + 1;
        -- PDF §12 upgrade notice: a low-risk message through the normal campaign gates
        INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
          recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
        SELECT v_seller, r.customer_id, 'customer', 'loyalty_upgrade', 'ارتقای رده وفاداری',
               format('مشتری به رده %s رسید؛ اطلاع‌رسانی مزایای رده.', r.new_name), 'tier_upgrade',
               jsonb_build_object('tier', r.new_tier, 'tier_name', r.new_name, 'previous_tier', r.tier,
                                  'qualifying_points', r.qualifying, 'threshold', r.new_min, 'benefits', r.new_benefits,
                                  'window_days', pg.tier_window_days),
               1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'approved', now(), 'auto: low risk',
               format('loyalty_upgrade:%s:%s', r.customer_id, r.new_tier), now() + interval '7 days'
        FROM public.customers c WHERE c.seller_id = v_seller AND c.id = r.customer_id AND c.consent_sms AND NOT c.archived_for_marketing
        ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
      END IF;
    ELSIF r.tier_expires_at IS NULL OR r.tier_expires_at <= v_day THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      v_down := v_down + 1;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'earned', v_earned, 'reversed', v_reversed, 'expired', v_expired,
                            'upgraded', v_up, 'downgraded', v_down);
END
$$;

CREATE FUNCTION public.loyalty_redeem(p_customer_id uuid, p_points integer, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  pg       public.loyalty_programs%ROWTYPE;
  a        public.loyalty_accounts%ROWTYPE;
  prev     public.loyalty_transactions%ROWTYPE;
  v_left   integer := p_points;
  v_take   integer;
  v_bal    integer;
  v_tx     uuid;
  w        jsonb;
  l        record;
BEGIN
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the loyalty program is disabled' USING ERRCODE = '55000'; END IF;
  IF p_points IS NULL OR p_points < pg.min_redeem_points THEN
    RAISE EXCEPTION 'at least % points are needed to redeem', pg.min_redeem_points USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = p_customer_id AND erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  a := app.loyalty_account_for_update(v_seller, p_customer_id);
  SELECT * INTO prev FROM public.loyalty_transactions WHERE seller_id = v_seller AND idempotency_key = 'redeem:' || p_idempotency_key;
  IF FOUND THEN
    IF prev.loyalty_account_id <> a.id OR prev.points <> p_points THEN
      RAISE EXCEPTION 'idempotency key % was already used for a different redemption', p_idempotency_key USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('transaction_id', prev.id, 'points_balance', prev.balance_after, 'duplicate', true);
  END IF;
  IF a.points_balance < p_points THEN
    RAISE EXCEPTION 'not enough points (% available)', a.points_balance USING ERRCODE = '23514';
  END IF;
  UPDATE public.loyalty_accounts SET points_balance = points_balance - p_points WHERE id = a.id RETURNING points_balance INTO v_bal;
  w := app.wallet_credit_at(v_seller, p_customer_id, p_points * pg.point_value_toman, 'تبدیل امتیاز وفاداری', 'system', a.id,
                            NULL, 'loyalty:' || p_idempotency_key, now());
  INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
    source_entity_type, source_entity_id, reason, idempotency_key, actor)
  VALUES (v_seller, a.id, 'redeem', -1, p_points, v_bal, 'redemption', (w ->> 'transaction_id')::uuid,
          'تبدیل امتیاز به اعتبار کیف پول', 'redeem:' || p_idempotency_key, app.current_user_id())
  RETURNING id INTO v_tx;
  FOR l IN SELECT id, remaining_points FROM public.loyalty_transactions
            WHERE seller_id = v_seller AND loyalty_account_id = a.id AND transaction_type = 'earn' AND remaining_points > 0
            ORDER BY expires_at, seq FOR UPDATE LOOP
    EXIT WHEN v_left = 0;
    v_take := least(v_left, l.remaining_points);
    UPDATE public.loyalty_transactions SET remaining_points = remaining_points - v_take WHERE id = l.id;
    v_left := v_left - v_take;
  END LOOP;
  IF v_left <> 0 THEN RAISE EXCEPTION 'loyalty ledger out of balance for account %', a.id USING ERRCODE = 'XX000'; END IF;
  RETURN jsonb_build_object('transaction_id', v_tx, 'points_balance', v_bal, 'wallet', w, 'duplicate', false);
END
$$;

/** Balance audit: accounts whose balance disagrees with their open lots or their ledger. Empty = healthy. */
CREATE FUNCTION public.loyalty_audit()
RETURNS TABLE (loyalty_account_id uuid, points_balance integer, lots_remaining bigint, ledger_sum bigint)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT x.id, x.points_balance, x.lots, x.ledger FROM (
    SELECT a.id, a.points_balance,
           coalesce((SELECT sum(t.remaining_points) FROM public.loyalty_transactions t WHERE t.loyalty_account_id = a.id AND t.transaction_type = 'earn'), 0) AS lots,
           coalesce((SELECT sum(t.direction * t.points) FROM public.loyalty_transactions t WHERE t.loyalty_account_id = a.id), 0) AS ledger
    FROM public.loyalty_accounts a WHERE a.seller_id = app.current_seller_id()) x
  WHERE x.points_balance <> x.lots OR x.points_balance <> x.ledger
$$;

REVOKE ALL ON FUNCTION app.loyalty_ledger_guard(), app.loyalty_program(uuid), app.loyalty_account_for_update(uuid, uuid),
  public.accrue_loyalty(date), public.loyalty_redeem(uuid, integer, text), public.loyalty_audit() FROM PUBLIC;
GRANT CREATE ON SCHEMA public, app TO app_definer;
ALTER FUNCTION app.loyalty_program(uuid) OWNER TO app_definer;
ALTER FUNCTION app.loyalty_account_for_update(uuid, uuid) OWNER TO app_definer;
ALTER FUNCTION public.accrue_loyalty(date) OWNER TO app_definer;
ALTER FUNCTION public.loyalty_redeem(uuid, integer, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public, app FROM app_definer;
GRANT EXECUTE ON FUNCTION public.accrue_loyalty(date) TO app_worker;
GRANT EXECUTE ON FUNCTION public.loyalty_redeem(uuid, integer, text), public.loyalty_audit() TO authenticated;

ALTER TABLE public.smart_suggestions DROP CONSTRAINT smart_suggestions_suggestion_type_check;
ALTER TABLE public.smart_suggestions ADD CONSTRAINT smart_suggestions_suggestion_type_check CHECK (suggestion_type IN
  ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'dead_stock_clearance', 'restock_alert', 'no_action', 'loyalty_upgrade'));

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده تا یک سال برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade')
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive);
END
$function$;


-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.loyalty_transactions) OR EXISTS (SELECT 1 FROM public.smart_suggestions WHERE suggestion_type = 'loyalty_upgrade'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0030: loyalty points exist (customer value; use --allow-data-loss after exporting)';
  END IF;
END $$;

-- with --allow-data-loss: upgrade notices go (their outcome rows first)
DELETE FROM public.action_outcome_logs WHERE suggestion_id IN (SELECT id FROM public.smart_suggestions WHERE suggestion_type = 'loyalty_upgrade');
DELETE FROM public.smart_suggestions WHERE suggestion_type = 'loyalty_upgrade';
ALTER TABLE public.smart_suggestions DROP CONSTRAINT smart_suggestions_suggestion_type_check;
ALTER TABLE public.smart_suggestions ADD CONSTRAINT smart_suggestions_suggestion_type_check CHECK (suggestion_type IN
  ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'dead_stock_clearance', 'restock_alert', 'no_action'));

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell')
    GROUP BY 1, 2, 3, 4, 5, 6, 7
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive);
END
$function$;


DROP FUNCTION IF EXISTS public.loyalty_audit();
DROP FUNCTION IF EXISTS public.loyalty_redeem(uuid, integer, text);
DROP FUNCTION IF EXISTS public.accrue_loyalty(date);
DROP FUNCTION IF EXISTS app.loyalty_account_for_update(uuid, uuid);
DROP FUNCTION IF EXISTS app.loyalty_program(uuid);
DROP TRIGGER IF EXISTS loyalty_transactions_no_truncate ON public.loyalty_transactions;
DROP TRIGGER IF EXISTS loyalty_transactions_append_only ON public.loyalty_transactions;
DROP TABLE IF EXISTS public.loyalty_transactions;
DROP TABLE IF EXISTS public.loyalty_accounts;
DROP TABLE IF EXISTS public.loyalty_tiers;
DROP TABLE IF EXISTS public.loyalty_programs;
DROP FUNCTION IF EXISTS app.loyalty_ledger_guard();
