-- =============================================================================
-- 20261005000031_referral
-- Phase 3 (part 3): Referral engine (PDF §3 Referral Logs, §9, §18 referral
-- KPIs, §20 POST /referrals/invite, GET /referrals, POST /referrals/{id}/approve-reward).
--
-- referral_programs  per seller rules: referrer eligibility (min orders,
--                    min satisfaction), referee first-purchase credit, referrer
--                    reward (wallet credit or loyalty points), min order amount,
--                    hold days (return window), yearly reward cap per referrer,
--                    registration expiry, fraud review / block thresholds
-- referral_logs      PDF columns + fraud_reasons, expires_at, review_note,
--                    idempotency_key; every status change audited
-- Flow
--   1. invite_referral(customer) (owner): eligible = 2+ valid completed orders,
--      satisfaction >= threshold, no unresolved complaint (90 days), SMS
--      consent and not archived (no opt-out), never flagged for fraud; never a
--      new or dissatisfied customer. Generates the referral_code and queues an
--      approved 'referral_invite' message through the campaign gates.
--   2. register_referral(referee, code) (any member, at sign-up): fraud score
--      (self-referral, same phone/email as the referrer or another customer,
--      referee already bought, referrer's referral volume); >= block ->
--      rejected; >= review -> review (owner decides); else registered and the
--      referee gets the first-purchase wallet credit.
--   3. process_referrals(as_of) (nightly worker): first valid completed order
--      >= min amount -> qualified (invoices.referral_id); after hold_days, if
--      still valid -> referrer rewarded (cap per 365 days) -> rewarded; a
--      refunded/cancelled first order reverses what is left of the referrer
--      credit -> reversed; no qualifying order by expires_at -> expired.
--   4. decide_referral(id, approve, note) (owner): manual review.
-- kpi_summary gains the referral section (invitations, registrations,
--   referred orders, conversion, reward cost, fraud rate, net profit per
--   referred customer, referral ROI).
-- Down: refused while referral logs exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.referral_programs (
  seller_id               uuid PRIMARY KEY REFERENCES public.sellers (id),
  enabled                 boolean NOT NULL DEFAULT true,
  min_referrer_orders     integer NOT NULL DEFAULT 2 CHECK (min_referrer_orders >= 2),
  min_satisfaction        integer NOT NULL DEFAULT 70 CHECK (min_satisfaction BETWEEN 0 AND 100),
  referee_reward          numeric(14, 2) NOT NULL DEFAULT 50000 CHECK (referee_reward >= 0),
  referee_reward_days     integer NOT NULL DEFAULT 30 CHECK (referee_reward_days BETWEEN 7 AND 180),
  referrer_reward_type    text NOT NULL DEFAULT 'wallet' CHECK (referrer_reward_type IN ('wallet', 'points')),
  referrer_reward         numeric(14, 2) NOT NULL DEFAULT 100000 CHECK (referrer_reward > 0),
  min_order_amount        numeric(14, 2) NOT NULL DEFAULT 500000 CHECK (min_order_amount >= 0),
  hold_days               integer NOT NULL DEFAULT 14 CHECK (hold_days BETWEEN 0 AND 90),
  max_rewards_per_year    integer NOT NULL DEFAULT 10 CHECK (max_rewards_per_year BETWEEN 1 AND 100),
  registration_valid_days integer NOT NULL DEFAULT 60 CHECK (registration_valid_days BETWEEN 7 AND 365),
  fraud_review_score      integer NOT NULL DEFAULT 40 CHECK (fraud_review_score BETWEEN 1 AND 100),
  fraud_block_score       integer NOT NULL DEFAULT 80 CHECK (fraud_block_score BETWEEN 1 AND 100),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT referral_programs_fraud_order CHECK (fraud_review_score < fraud_block_score)
);

CREATE TABLE public.referral_logs (
  id                  uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id           uuid NOT NULL REFERENCES public.sellers (id),
  referrer_id         uuid NOT NULL,
  referee_id          uuid NOT NULL,
  referral_code       text NOT NULL,
  status              text NOT NULL CHECK (status IN ('review', 'registered', 'qualified', 'rewarded', 'rejected', 'expired', 'reversed')),
  first_order_id      uuid,
  reward_for_referrer numeric(14, 2),
  reward_for_referee  numeric(14, 2),
  fraud_score         integer NOT NULL DEFAULT 0 CHECK (fraud_score BETWEEN 0 AND 100),
  fraud_reasons       jsonb NOT NULL DEFAULT '[]'::jsonb,
  expires_at          timestamptz NOT NULL,
  approved_at         timestamptz,
  rewarded_at         timestamptz,
  review_note         text,
  idempotency_key     text NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT referral_logs_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT referral_logs_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT referral_logs_one_per_referee UNIQUE (seller_id, referee_id),
  CONSTRAINT referral_logs_not_self CHECK (referrer_id <> referee_id),
  CONSTRAINT referral_logs_referrer_fk FOREIGN KEY (seller_id, referrer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT referral_logs_referee_fk FOREIGN KEY (seller_id, referee_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT referral_logs_order_fk FOREIGN KEY (seller_id, first_order_id) REFERENCES public.invoices (seller_id, id)
);
CREATE INDEX idx_referral_logs_seller_referrer ON public.referral_logs (seller_id, referrer_id, created_at);
CREATE INDEX idx_referral_logs_seller_status ON public.referral_logs (seller_id, status, created_at);

ALTER TABLE public.invoices ADD COLUMN referral_id uuid,
  ADD CONSTRAINT invoices_referral_fk FOREIGN KEY (seller_id, referral_id) REFERENCES public.referral_logs (seller_id, id);
GRANT SELECT, UPDATE (referral_id) ON public.invoices TO app_definer;

ALTER TABLE public.referral_programs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.referral_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY referral_programs_tenant_select ON public.referral_programs FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY referral_programs_owner_write ON public.referral_programs FOR ALL TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY referral_logs_tenant_select ON public.referral_logs FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY referral_programs_definer_tenant ON public.referral_programs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY referral_logs_definer_tenant ON public.referral_logs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER referral_programs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.referral_programs FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER referral_logs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.referral_logs FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER referral_programs_touch_updated_at BEFORE UPDATE ON public.referral_programs FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER referral_logs_touch_updated_at BEFORE UPDATE ON public.referral_logs FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER referral_logs_audit AFTER INSERT OR UPDATE ON public.referral_logs
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('referral', 'seller_id', 'referrer_id,referee_id,status,first_order_id,reward_for_referrer,reward_for_referee,fraud_score,review_note');
CREATE TRIGGER referral_programs_audit AFTER INSERT OR UPDATE ON public.referral_programs
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('referral_program', 'seller_id', 'enabled,min_referrer_orders,min_satisfaction,referee_reward,referrer_reward_type,referrer_reward,min_order_amount,hold_days,max_rewards_per_year,fraud_review_score,fraud_block_score');
REVOKE ALL ON public.referral_programs, public.referral_logs FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.referral_programs TO authenticated;
GRANT SELECT ON public.referral_logs TO authenticated;
GRANT SELECT, INSERT ON public.referral_programs, public.referral_logs TO app_definer;
GRANT UPDATE (status, first_order_id, reward_for_referrer, reward_for_referee, approved_at, rewarded_at, review_note) ON public.referral_logs TO app_definer;
GRANT UPDATE (referral_code, referred_by_customer_id) ON public.customers TO app_definer;

ALTER TABLE public.wallet_transactions DROP CONSTRAINT wallet_transactions_source_entity_type_check;
ALTER TABLE public.wallet_transactions ADD CONSTRAINT wallet_transactions_source_entity_type_check
  CHECK (source_entity_type IN ('manual', 'campaign', 'suggestion', 'invoice', 'system', 'referral'));
ALTER TABLE public.smart_suggestions DROP CONSTRAINT smart_suggestions_suggestion_type_check;
ALTER TABLE public.smart_suggestions ADD CONSTRAINT smart_suggestions_suggestion_type_check CHECK (suggestion_type IN
  ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'dead_stock_clearance', 'restock_alert', 'no_action', 'loyalty_upgrade', 'referral_invite'));

CREATE FUNCTION app.referral_program(p_seller uuid)
RETURNS public.referral_programs
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  p public.referral_programs%ROWTYPE;
BEGIN
  INSERT INTO public.referral_programs (seller_id) VALUES (p_seller) ON CONFLICT (seller_id) DO NOTHING;
  SELECT * INTO p FROM public.referral_programs WHERE seller_id = p_seller;
  RETURN p;
END
$$;

/** Why a customer may not refer (empty array = eligible). PDF §9: never a new or dissatisfied customer. */
CREATE FUNCTION app.referral_ineligibility(p_seller uuid, p_customer uuid, p_as_of date)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH p AS (SELECT * FROM public.referral_programs WHERE seller_id = p_seller),
  c AS (SELECT * FROM public.customers WHERE seller_id = p_seller AND id = p_customer),
  o AS (SELECT count(*) AS n FROM public.v_valid_invoices WHERE seller_id = p_seller AND customer_id = p_customer
          AND status = 'completed' AND purchased_at < app.day_start(p_as_of)),
  s AS (SELECT satisfaction_score FROM public.customer_rfm(p_as_of) WHERE customer_id = p_customer)
  SELECT coalesce(jsonb_agg(x) FILTER (WHERE x IS NOT NULL), '[]'::jsonb) FROM (
    SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM c) THEN 'customer_not_found' END AS x
    UNION ALL SELECT CASE WHEN (SELECT erased_at FROM c) IS NOT NULL THEN 'erased' END
    UNION ALL SELECT CASE WHEN (SELECT n FROM o) < coalesce((SELECT min_referrer_orders FROM p), 2) THEN 'too_few_orders' END
    UNION ALL SELECT CASE WHEN coalesce((SELECT satisfaction_score FROM s), 0) < coalesce((SELECT min_satisfaction FROM p), 70) THEN 'satisfaction_below_threshold' END
    UNION ALL SELECT CASE WHEN EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = p_seller AND e.customer_id = p_customer
                AND e.event_type = 'complained' AND e.occurred_at > app.day_start(p_as_of) - interval '90 days'
                AND coalesce((e.metadata ->> 'resolved')::boolean, false) = false) THEN 'unresolved_complaint' END
    UNION ALL SELECT CASE WHEN NOT coalesce((SELECT consent_sms FROM c), false) OR coalesce((SELECT archived_for_marketing FROM c), true)
                THEN 'opted_out_or_no_consent' END
    UNION ALL SELECT CASE WHEN EXISTS (SELECT 1 FROM public.referral_logs r WHERE r.seller_id = p_seller AND r.referrer_id = p_customer
                AND r.fraud_score >= coalesce((SELECT fraud_block_score FROM p), 80)) THEN 'fraud_flag' END
  ) z
$$;

CREATE FUNCTION public.invite_referral(p_customer_id uuid, p_as_of date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_as_of  date := coalesce(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  pg       public.referral_programs%ROWTYPE;
  v_why    jsonb;
  v_code   text;
  v_sid    uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner approves referral invitations' USING ERRCODE = '42501';
  END IF;
  pg := app.referral_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the referral program is disabled' USING ERRCODE = '55000'; END IF;
  v_why := app.referral_ineligibility(v_seller, p_customer_id, v_as_of);
  IF v_why ? 'customer_not_found' THEN RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002'; END IF;
  IF jsonb_array_length(v_why) > 0 THEN
    RETURN jsonb_build_object('invited', false, 'reasons', v_why);
  END IF;
  SELECT referral_code INTO v_code FROM public.customers WHERE seller_id = v_seller AND id = p_customer_id FOR UPDATE;
  IF v_code IS NULL THEN
    v_code := 'R' || upper(substr(md5(v_seller::text || p_customer_id::text), 1, 7));
    UPDATE public.customers SET referral_code = v_code WHERE seller_id = v_seller AND id = p_customer_id;
  END IF;
  INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
    reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
    recommended_channel, recommended_tone, recommended_incentive, status, approved_at, approved_by, decision_note, idempotency_key, expires_at)
  VALUES (v_seller, p_customer_id, 'customer', 'referral_invite', 'دعوت به معرفی دوستان',
          'مشتری راضی با دست‌کم دو خرید؛ دعوت تأییدشده مالک برای معرفی دوستان.', 'referral_eligible',
          jsonb_build_object('referral_code', v_code, 'referee_reward', pg.referee_reward, 'referrer_reward', pg.referrer_reward,
                             'referrer_reward_type', pg.referrer_reward_type, 'min_order_amount', pg.min_order_amount,
                             'eligibility', jsonb_build_object('min_orders', pg.min_referrer_orders, 'min_satisfaction', pg.min_satisfaction)),
          1, 0, 0, 0, 'low', 'sms', 'encouraging', 'none', 'approved', now(), app.current_user_id(), 'owner invite',
          format('referral_invite:%s', p_customer_id), now() + interval '7 days')
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_sid;
  RETURN jsonb_build_object('invited', v_sid IS NOT NULL, 'referral_code', v_code, 'suggestion_id', v_sid,
                            'reason', CASE WHEN v_sid IS NULL THEN 'already_invited' END);
END
$$;

CREATE FUNCTION public.register_referral(p_referee_id uuid, p_code text, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.referral_programs%ROWTYPE;
  ref       public.customers%ROWTYPE;
  ree       public.customers%ROWTYPE;
  prev      public.referral_logs%ROWTYPE;
  v_score   integer := 0;
  v_reasons jsonb := '[]'::jsonb;
  v_status  text;
  v_id      uuid;
  v_today   date := (now() AT TIME ZONE app.business_tz())::date;
BEGIN
  pg := app.referral_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the referral program is disabled' USING ERRCODE = '55000'; END IF;
  SELECT * INTO prev FROM public.referral_logs WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF prev.referee_id <> p_referee_id OR prev.referral_code <> upper(btrim(p_code)) THEN
      RAISE EXCEPTION 'idempotency key % was already used for a different referral', p_idempotency_key USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('referral_id', prev.id, 'status', prev.status, 'duplicate', true);
  END IF;
  SELECT * INTO ref FROM public.customers WHERE seller_id = v_seller AND referral_code = upper(btrim(p_code)) AND erased_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown referral code' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO ree FROM public.customers WHERE seller_id = v_seller AND id = p_referee_id AND erased_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002'; END IF;
  IF ree.id = ref.id THEN RAISE EXCEPTION 'a customer cannot refer themselves' USING ERRCODE = '23514'; END IF;
  IF ree.referred_by_customer_id IS NOT NULL OR EXISTS (SELECT 1 FROM public.referral_logs WHERE seller_id = v_seller AND referee_id = ree.id) THEN
    RAISE EXCEPTION 'this customer was already referred' USING ERRCODE = '23505';
  END IF;

  -- fraud signals (PDF §9): each adds to the score, with its reason
  IF ree.phone IS NOT NULL AND ree.phone = ref.phone THEN v_score := v_score + 100; v_reasons := v_reasons || '"same_phone_as_referrer"'; END IF;
  IF ree.email IS NOT NULL AND lower(ree.email) = lower(ref.email) THEN v_score := v_score + 100; v_reasons := v_reasons || '"same_email_as_referrer"'; END IF;
  IF ree.phone IS NOT NULL AND EXISTS (SELECT 1 FROM public.customers o WHERE o.seller_id = v_seller AND o.id NOT IN (ree.id, ref.id) AND o.phone = ree.phone) THEN
    v_score := v_score + 50; v_reasons := v_reasons || '"phone_shared_with_another_customer"'; END IF;
  IF EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = ree.id AND i.status = 'completed') THEN
    v_score := v_score + 100; v_reasons := v_reasons || '"referee_already_a_buyer"'; END IF;
  IF (SELECT count(*) FROM public.referral_logs r WHERE r.seller_id = v_seller AND r.referrer_id = ref.id AND r.created_at > now() - interval '7 days') >= 3 THEN
    v_score := v_score + 40; v_reasons := v_reasons || '"many_referrals_in_7_days"'; END IF;
  IF jsonb_array_length(app.referral_ineligibility(v_seller, ref.id, v_today)) > 0 THEN
    v_score := v_score + 40; v_reasons := v_reasons || '"referrer_not_eligible"'; END IF;
  v_score := least(v_score, 100);
  v_status := CASE WHEN v_score >= pg.fraud_block_score THEN 'rejected' WHEN v_score >= pg.fraud_review_score THEN 'review' ELSE 'registered' END;

  INSERT INTO public.referral_logs (seller_id, referrer_id, referee_id, referral_code, status, fraud_score, fraud_reasons,
    reward_for_referee, expires_at, approved_at, review_note, idempotency_key)
  VALUES (v_seller, ref.id, ree.id, ref.referral_code, v_status, v_score, v_reasons,
          CASE WHEN v_status = 'registered' AND pg.referee_reward > 0 THEN pg.referee_reward END,
          now() + make_interval(days => pg.registration_valid_days),
          CASE WHEN v_status = 'registered' THEN now() END,
          CASE WHEN v_status = 'rejected' THEN 'auto: fraud score' END, p_idempotency_key)
  RETURNING id INTO v_id;
  IF v_status <> 'rejected' THEN
    UPDATE public.customers SET referred_by_customer_id = ref.id WHERE seller_id = v_seller AND id = ree.id;
  END IF;
  IF v_status = 'registered' AND pg.referee_reward > 0 THEN
    PERFORM app.wallet_credit_at(v_seller, ree.id, pg.referee_reward, 'هدیه خرید اول (معرفی دوست)', 'referral', v_id,
                                 now() + make_interval(days => pg.referee_reward_days), 'referral:referee:' || v_id, now());
  END IF;
  RETURN jsonb_build_object('referral_id', v_id, 'status', v_status, 'fraud_score', v_score, 'fraud_reasons', v_reasons, 'duplicate', false);
END
$$;

/** Owner decision on a referral waiting for review. Approval releases the referee's first-purchase credit. */
CREATE FUNCTION public.decide_referral(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  pg       public.referral_programs%ROWTYPE;
  r        public.referral_logs%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner decides on referrals' USING ERRCODE = '42501';
  END IF;
  IF NOT p_approve AND length(btrim(coalesce(p_note, ''))) = 0 THEN
    RAISE EXCEPTION 'a reason is required to reject' USING ERRCODE = '22023';
  END IF;
  pg := app.referral_program(v_seller);
  SELECT * INTO r FROM public.referral_logs WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'referral not found' USING ERRCODE = 'P0002'; END IF;
  IF r.status <> 'review' THEN RETURN jsonb_build_object('decided', false, 'reason', 'not_in_review', 'status', r.status); END IF;
  IF p_approve THEN
    UPDATE public.referral_logs SET status = 'registered', approved_at = now(), review_note = nullif(btrim(coalesce(p_note, '')), ''),
           reward_for_referee = CASE WHEN pg.referee_reward > 0 THEN pg.referee_reward END
     WHERE id = r.id;
    IF pg.referee_reward > 0 THEN
      PERFORM app.wallet_credit_at(v_seller, r.referee_id, pg.referee_reward, 'هدیه خرید اول (معرفی دوست)', 'referral', r.id,
                                   now() + make_interval(days => pg.referee_reward_days), 'referral:referee:' || r.id, now());
    END IF;
  ELSE
    UPDATE public.referral_logs SET status = 'rejected', review_note = btrim(p_note) WHERE id = r.id;
    UPDATE public.customers SET referred_by_customer_id = NULL WHERE seller_id = v_seller AND id = r.referee_id;
  END IF;
  RETURN jsonb_build_object('decided', true, 'status', CASE WHEN p_approve THEN 'registered' ELSE 'rejected' END);
END
$$;

CREATE FUNCTION public.process_referrals(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  pg       public.referral_programs%ROWTYPE;
  v_day    timestamptz := app.day_start(p_as_of);
  r        record;
  w        jsonb;
  v_q integer := 0;  v_rw integer := 0;  v_rv integer := 0;  v_ex integer := 0;  v_cap integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.referral_program(v_seller);

  -- qualified: the referee's first valid completed order (after registration) of at least the minimum amount
  FOR r IN
    SELECT rl.id, i.id AS inv FROM public.referral_logs rl
    CROSS JOIN LATERAL (
      SELECT i.id FROM public.v_valid_invoices i
       WHERE i.seller_id = v_seller AND i.customer_id = rl.referee_id AND i.status = 'completed'
         AND i.purchased_at >= rl.created_at AND i.purchased_at < v_day AND i.total_amount >= pg.min_order_amount
       ORDER BY i.purchased_at, i.id LIMIT 1) i
    WHERE rl.seller_id = v_seller AND rl.status = 'registered'
  LOOP
    UPDATE public.referral_logs SET status = 'qualified', first_order_id = r.inv WHERE id = r.id;
    UPDATE public.invoices SET referral_id = r.id WHERE seller_id = v_seller AND id = r.inv;
    v_q := v_q + 1;
  END LOOP;

  -- refund before release: back to waiting (the order no longer qualifies)
  UPDATE public.referral_logs rl SET status = 'registered', first_order_id = NULL
   WHERE rl.seller_id = v_seller AND rl.status = 'qualified'
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = rl.first_order_id AND i.status = 'completed');

  -- release after the return window, within the yearly cap
  FOR r IN
    SELECT rl.id, rl.referrer_id FROM public.referral_logs rl
    JOIN public.invoices i ON i.seller_id = rl.seller_id AND i.id = rl.first_order_id
    WHERE rl.seller_id = v_seller AND rl.status = 'qualified' AND i.purchased_at < v_day - make_interval(days => pg.hold_days)
    ORDER BY i.purchased_at, rl.id
  LOOP
    IF (SELECT count(*) FROM public.referral_logs x WHERE x.seller_id = v_seller AND x.referrer_id = r.referrer_id
          AND x.status = 'rewarded' AND x.rewarded_at > now() - interval '365 days') >= pg.max_rewards_per_year THEN
      UPDATE public.referral_logs SET status = 'rejected', review_note = 'reward cap reached' WHERE id = r.id;
      v_cap := v_cap + 1;
      CONTINUE;
    END IF;
    IF pg.referrer_reward_type = 'wallet' THEN
      PERFORM app.wallet_credit_at(v_seller, r.referrer_id, pg.referrer_reward, 'پاداش معرفی دوست', 'referral', r.id,
                                   NULL, 'referral:referrer:' || r.id, now());
    ELSE
      PERFORM app.loyalty_program(v_seller);
      DECLARE a public.loyalty_accounts%ROWTYPE;  v_bal integer;
      BEGIN
        a := app.loyalty_account_for_update(v_seller, r.referrer_id);
        UPDATE public.loyalty_accounts SET points_balance = points_balance + pg.referrer_reward::integer,
               lifetime_points = lifetime_points + pg.referrer_reward::integer WHERE id = a.id RETURNING points_balance INTO v_bal;
        INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
          remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
        VALUES (v_seller, a.id, 'earn', 1, pg.referrer_reward::integer, v_bal, pg.referrer_reward::integer,
                now() + interval '365 days', 'system', r.id, now(), 'پاداش معرفی دوست', 'referral:referrer:' || r.id);
      END;
    END IF;
    UPDATE public.referral_logs SET status = 'rewarded', rewarded_at = now(), reward_for_referrer = pg.referrer_reward WHERE id = r.id;
    v_rw := v_rw + 1;
  END LOOP;

  -- refund after release: take back what is left of the referrer's credit
  FOR r IN
    SELECT rl.id, t.id AS tx, t.remaining_amount FROM public.referral_logs rl
    LEFT JOIN public.wallet_transactions t ON t.seller_id = rl.seller_id AND t.idempotency_key = 'referral:referrer:' || rl.id
    WHERE rl.seller_id = v_seller AND rl.status = 'rewarded'
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = rl.first_order_id AND i.status = 'completed')
  LOOP
    IF r.tx IS NOT NULL AND r.remaining_amount > 0 THEN
      UPDATE public.wallet_accounts SET balance = balance - r.remaining_amount
       WHERE id = (SELECT wallet_account_id FROM public.wallet_transactions WHERE id = r.tx);
      INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
        reason, source_entity_type, source_entity_id, reversal_of_transaction_id, idempotency_key)
      SELECT v_seller, t.wallet_account_id, 'reversal', -1, r.remaining_amount, a.balance, 'برگشت پاداش معرفی (مرجوعی خرید اول)',
             'referral', r.id, t.id, 'referral:reverse:' || r.id
        FROM public.wallet_transactions t JOIN public.wallet_accounts a ON a.id = t.wallet_account_id WHERE t.id = r.tx;
      INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount)
      SELECT v_seller, x.id, r.tx, r.remaining_amount FROM public.wallet_transactions x WHERE x.seller_id = v_seller AND x.idempotency_key = 'referral:reverse:' || r.id;
      UPDATE public.wallet_transactions SET remaining_amount = 0, consumed_at = now() WHERE id = r.tx;
    END IF;
    UPDATE public.referral_logs SET status = 'reversed', review_note = 'first order refunded or cancelled' WHERE id = r.id;
    v_rv := v_rv + 1;
  END LOOP;

  UPDATE public.referral_logs SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('registered', 'review') AND expires_at <= v_day;
  GET DIAGNOSTICS v_ex = ROW_COUNT;

  RETURN jsonb_build_object('as_of', p_as_of, 'qualified', v_q, 'rewarded', v_rw, 'reversed', v_rv, 'expired', v_ex, 'capped', v_cap);
END
$$;

REVOKE ALL ON FUNCTION app.referral_program(uuid), app.referral_ineligibility(uuid, uuid, date),
  public.invite_referral(uuid, date), public.register_referral(uuid, text, text), public.decide_referral(uuid, boolean, text),
  public.process_referrals(date) FROM PUBLIC;
GRANT CREATE ON SCHEMA public, app TO app_definer;
ALTER FUNCTION app.referral_program(uuid) OWNER TO app_definer;
ALTER FUNCTION app.referral_ineligibility(uuid, uuid, date) OWNER TO app_definer;
ALTER FUNCTION public.invite_referral(uuid, date) OWNER TO app_definer;
ALTER FUNCTION public.register_referral(uuid, text, text) OWNER TO app_definer;
ALTER FUNCTION public.decide_referral(uuid, boolean, text) OWNER TO app_definer;
ALTER FUNCTION public.process_referrals(date) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public, app FROM app_definer;
GRANT EXECUTE ON FUNCTION public.invite_referral(uuid, date), public.register_referral(uuid, text, text),
  public.decide_referral(uuid, boolean, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.process_referrals(date) TO app_worker;
GRANT EXECUTE ON FUNCTION app.referral_ineligibility(uuid, uuid, date) TO authenticated;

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
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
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
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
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

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(c.message, '{referral_code}', coalesce(cu.referral_code, '')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(ipi_days), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE expected_next_purchase IS NOT NULL) AS predicted,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', app.kpi_na('bundle offers taken / bundle offers made', 'bundles are not executed yet (dead-stock bundles are owner decisions)')),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', app.kpi_na('|expected − actual next purchase|', 'needs a history of stored forecasts')),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', app.kpi_na('time to produce a prediction', 'not instrumented yet'),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;


-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.referral_logs) OR EXISTS (SELECT 1 FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite')
      OR EXISTS (SELECT 1 FROM public.wallet_transactions WHERE source_entity_type = 'referral'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0031: referrals exist (rewards and relations; use --allow-data-loss after exporting)';
  END IF;
END $$;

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

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email, c.message, cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(ipi_days), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE expected_next_purchase IS NOT NULL) AS predicted,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', app.kpi_na('bundle offers taken / bundle offers made', 'bundles are not executed yet (dead-stock bundles are owner decisions)')),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi_na('referral profit / reward cost', 'referrals arrive in phase 3')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', app.kpi_na('|expected − actual next purchase|', 'needs a history of stored forecasts')),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', app.kpi_na('time to produce a prediction', 'not instrumented yet'),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;


-- with --allow-data-loss: invites go; referral wallet rows stay but are relabelled 'system' (the ledger is append-only)
DELETE FROM public.action_outcome_logs WHERE suggestion_id IN (SELECT id FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite');
DELETE FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite';
ALTER TABLE public.smart_suggestions DROP CONSTRAINT smart_suggestions_suggestion_type_check;
ALTER TABLE public.smart_suggestions ADD CONSTRAINT smart_suggestions_suggestion_type_check CHECK (suggestion_type IN
  ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'dead_stock_clearance', 'restock_alert', 'no_action', 'loyalty_upgrade'));
ALTER TABLE public.wallet_transactions DISABLE TRIGGER wallet_transactions_append_only;
UPDATE public.wallet_transactions SET source_entity_type = 'system' WHERE source_entity_type = 'referral';
ALTER TABLE public.wallet_transactions ENABLE TRIGGER wallet_transactions_append_only;
ALTER TABLE public.wallet_transactions DROP CONSTRAINT wallet_transactions_source_entity_type_check;
ALTER TABLE public.wallet_transactions ADD CONSTRAINT wallet_transactions_source_entity_type_check
  CHECK (source_entity_type IN ('manual', 'campaign', 'suggestion', 'invoice', 'system'));

DROP FUNCTION IF EXISTS public.process_referrals(date);
DROP FUNCTION IF EXISTS public.decide_referral(uuid, boolean, text);
DROP FUNCTION IF EXISTS public.register_referral(uuid, text, text);
DROP FUNCTION IF EXISTS public.invite_referral(uuid, date);
DROP FUNCTION IF EXISTS app.referral_ineligibility(uuid, uuid, date);
DROP FUNCTION IF EXISTS app.referral_program(uuid);
UPDATE public.invoices SET referral_id = NULL WHERE referral_id IS NOT NULL;
ALTER TABLE public.invoices DROP CONSTRAINT invoices_referral_fk, DROP COLUMN referral_id;
DROP TABLE IF EXISTS public.referral_logs;
DROP TABLE IF EXISTS public.referral_programs;
