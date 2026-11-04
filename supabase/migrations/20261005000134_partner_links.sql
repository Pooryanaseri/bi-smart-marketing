-- =============================================================================
-- 20261005000134_partner_links
-- «همکار فروش»: a page, a blogger or a neighbouring shop gets its own gift link;
-- the store pays a share of the NET PROFIT of the customers it brought, not of
-- their sales, so a partner can never cost more than the sale left (GR-06).
-- - gift_links.partner_name / partner_phone / commission_pct (1–50) /
--   commission_days (30–365): a partner link is a story link with a partner. Its
--   visitors claim the same profit-gated first-purchase gift (0130).
-- - public.create_partner_link(name, phone, pct, gift, days, commission_days):
--   owner only, the gift gate applies (the refusal carries the numbers).
-- - partner_payouts + public.record_partner_payout(link, amount, note, key):
--   owner only, what was paid to the partner.
-- - public.partner_report(): per partner: people who came, buyers, revenue, net
--   profit of their valid purchases within commission_days of the claim (GR-08),
--   commission = pct x max(net profit, 0), paid, still owed.
-- - gift_report lists story links without partners (partners have their own).
-- Down: refused while payouts exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.gift_links
  ADD COLUMN partner_name text CONSTRAINT gift_links_partner_name_check CHECK (char_length(btrim(partner_name)) BETWEEN 2 AND 80),
  ADD COLUMN partner_phone text CONSTRAINT gift_links_partner_phone_check CHECK (partner_phone ~ '^\+989[0-9]{9}$'),
  ADD COLUMN commission_pct numeric(5, 2) CONSTRAINT gift_links_commission_pct_check CHECK (commission_pct BETWEEN 1 AND 50),
  ADD COLUMN commission_days smallint CONSTRAINT gift_links_commission_days_check CHECK (commission_days BETWEEN 30 AND 365),
  ADD CONSTRAINT gift_links_partner_complete CHECK ((partner_name IS NULL) = (commission_pct IS NULL) AND (partner_name IS NULL) = (commission_days IS NULL)
    AND (partner_name IS NULL OR kind = 'story'));

CREATE TABLE public.partner_payouts (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  link_id         uuid NOT NULL,
  amount          numeric(14, 2) NOT NULL CONSTRAINT partner_payouts_amount_check CHECK (amount > 0),
  note            text CONSTRAINT partner_payouts_note_check CHECK (char_length(note) <= 200),
  paid_by         uuid,
  paid_at         timestamptz NOT NULL DEFAULT now(),
  idempotency_key text NOT NULL,
  CONSTRAINT partner_payouts_link_fk FOREIGN KEY (seller_id, link_id) REFERENCES public.gift_links (seller_id, id),
  CONSTRAINT partner_payouts_idempotency UNIQUE (seller_id, idempotency_key)
);
COMMENT ON TABLE public.partner_payouts IS 'what the store paid a sales partner (0134)';
CREATE INDEX idx_partner_payouts_seller_link ON public.partner_payouts (seller_id, link_id, paid_at);
ALTER TABLE public.partner_payouts ENABLE ROW LEVEL SECURITY;
CREATE POLICY partner_payouts_tenant_select ON public.partner_payouts FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY partner_payouts_definer_tenant ON public.partner_payouts FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.partner_payouts FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.partner_payouts TO authenticated;
GRANT SELECT, INSERT ON public.partner_payouts TO app_definer;
CREATE TRIGGER partner_payouts_enforce_seller_id BEFORE INSERT OR UPDATE ON public.partner_payouts
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

CREATE OR REPLACE FUNCTION public.create_partner_link(p_name text, p_phone text, p_pct numeric, p_amount numeric, p_days integer, p_commission_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_gate jsonb; v_id uuid; v_code text; v_phone text := app.normalize_phone(nullif(btrim(p_phone), ''));
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه همکار فروش تعریف می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_name IS NULL OR char_length(btrim(p_name)) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام همکار باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(p_phone), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه همکار درست نیست.' USING ERRCODE = '22023'; END IF;
  IF p_pct IS NULL OR p_pct NOT BETWEEN 1 AND 50 THEN RAISE EXCEPTION 'سهم همکار باید ۱ تا ۵۰ درصد سود باشد.' USING ERRCODE = '22023'; END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'اعتبار هدیه باید ۱ تا ۹۰ روز باشد.' USING ERRCODE = '22023'; END IF;
  IF p_commission_days IS NULL OR p_commission_days NOT BETWEEN 30 AND 365 THEN RAISE EXCEPTION 'دوره پورسانت باید ۳۰ تا ۳۶۵ روز باشد.' USING ERRCODE = '22023'; END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'مبلغ هدیه را وارد کنید.' USING ERRCODE = '22023'; END IF;
  v_gate := app.gift_gate(v_seller, p_amount);
  IF NOT (v_gate ->> 'ok')::boolean THEN RETURN jsonb_build_object('created', false, 'gate', v_gate); END IF;
  INSERT INTO public.gift_links (seller_id, kind, title, channel, gift_amount, gift_days, gate, created_by, idempotency_key,
                                 partner_name, partner_phone, commission_pct, commission_days)
  VALUES (v_seller, 'story', btrim(p_name), 'other', round(p_amount), p_days, v_gate, app.current_user_id(), 'partner:' || gen_random_uuid(),
          btrim(p_name), v_phone, p_pct, p_commission_days)
  RETURNING id, code INTO v_id, v_code;
  PERFORM app.audit_append(v_seller, 'partner_link.created', 'gift_link', v_id, NULL,
    jsonb_build_object('partner', btrim(p_name), 'commission_pct', p_pct, 'commission_days', p_commission_days, 'amount', round(p_amount), 'gate', v_gate));
  RETURN jsonb_build_object('created', true, 'id', v_id, 'code', v_code, 'gate', v_gate);
END
$function$;
ALTER FUNCTION public.create_partner_link(text, text, numeric, numeric, integer, integer) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.record_partner_payout(p_link uuid, p_amount numeric, p_note text, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_id uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه پرداخت به همکار را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'مبلغ پرداخت را وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 200 THEN RAISE EXCEPTION 'invalid idempotency key' USING ERRCODE = '22023'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.gift_links WHERE seller_id = v_seller AND id = p_link AND partner_name IS NOT NULL) THEN
    RAISE EXCEPTION 'partner not found' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.partner_payouts (seller_id, link_id, amount, note, paid_by, idempotency_key)
  VALUES (v_seller, p_link, round(p_amount), nullif(left(btrim(coalesce(p_note, '')), 200), ''), app.current_user_id(), p_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING RETURNING id INTO v_id;
  IF v_id IS NOT NULL THEN
    PERFORM app.audit_append(v_seller, 'partner.paid', 'gift_link', p_link, NULL, jsonb_build_object('amount', round(p_amount)));
  END IF;
  RETURN v_id;
END
$function$;
ALTER FUNCTION public.record_partner_payout(uuid, numeric, text, text) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.partner_report()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH b AS (
    SELECT g.link_id, g.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id AND l.partner_name IS NOT NULL
      LEFT JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
       AND i.purchased_at >= g.created_at AND i.purchased_at < g.created_at + make_interval(days => l.commission_days)
     GROUP BY g.link_id, g.customer_id
  ), per AS (
    SELECT link_id, count(*) AS people, count(*) FILTER (WHERE orders > 0) AS buyers, sum(revenue) AS revenue, sum(net_profit) AS net_profit
      FROM b GROUP BY link_id
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'code', l.code, 'name', l.partner_name, 'phone', l.partner_phone,
           'pct', l.commission_pct, 'commission_days', l.commission_days, 'amount', l.gift_amount, 'days', l.gift_days, 'active', l.active,
           'created_at', l.created_at, 'people', coalesce(p.people, 0), 'buyers', coalesce(p.buyers, 0),
           'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0),
           'commission', round(greatest(coalesce(p.net_profit, 0), 0) * l.commission_pct / 100),
           'paid', coalesce((SELECT sum(x.amount) FROM public.partner_payouts x WHERE x.seller_id = l.seller_id AND x.link_id = l.id), 0))
           ORDER BY l.created_at DESC), '[]'::jsonb)
  FROM public.gift_links l LEFT JOIN per p ON p.link_id = l.id
  WHERE l.partner_name IS NOT NULL
$function$;
REVOKE ALL ON FUNCTION public.create_partner_link(text, text, numeric, numeric, integer, integer), public.record_partner_payout(uuid, numeric, text, text),
  public.partner_report() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_partner_link(text, text, numeric, numeric, integer, integer), public.record_partner_payout(uuid, numeric, text, text),
  public.partner_report() TO authenticated;

CREATE OR REPLACE FUNCTION public.gift_report(p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH g AS (
    SELECT g.*, l.kind FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
     WHERE g.created_at >= now() - make_interval(days => p_days)
  ), buys AS (
    SELECT g.link_id, g.kind, g.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM g LEFT JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id
                AND i.status = 'completed' AND i.purchased_at >= g.created_at
     GROUP BY g.link_id, g.kind, g.customer_id
  ), used AS (
    SELECT g.link_id, coalesce(sum(a.amount), 0) AS used FROM g
      JOIN public.wallet_transactions t ON t.seller_id = g.seller_id AND t.transaction_type = 'credit'
       AND t.idempotency_key IN ('gift:story:' || g.id, 'referral:referee:' || g.referral_id)
      JOIN public.wallet_allocations a ON a.seller_id = t.seller_id AND a.credit_transaction_id = t.id
      JOIN public.wallet_transactions d ON d.id = a.transaction_id AND d.transaction_type = 'debit'
     GROUP BY g.link_id
  ), per AS (
    SELECT CASE WHEN b.kind = 'friend' THEN NULL ELSE b.link_id END AS link_id,
           count(*) AS claims, count(*) FILTER (WHERE b.orders > 0) AS buyers, sum(b.orders) AS orders,
           sum(b.revenue) AS revenue, sum(b.net_profit) AS net_profit
      FROM buys b GROUP BY 1
  ), gu AS (
    SELECT CASE WHEN l.kind = 'friend' THEN NULL ELSE u.link_id END AS link_id, sum(u.used) AS used
      FROM used u JOIN public.gift_links l ON l.id = u.link_id GROUP BY 1
  )
  SELECT jsonb_build_object('days', p_days,
    'links', coalesce((SELECT jsonb_agg(jsonb_build_object('id', l.id, 'code', l.code, 'title', l.title, 'channel', l.channel,
                'amount', l.gift_amount, 'days', l.gift_days, 'active', l.active, 'created_at', l.created_at, 'gate', l.gate,
                'claims', coalesce(p.claims, 0), 'buyers', coalesce(p.buyers, 0), 'orders', coalesce(p.orders, 0),
                'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0), 'gift_used', coalesce(u.used, 0))
                ORDER BY l.created_at DESC)
             FROM public.gift_links l LEFT JOIN per p ON p.link_id = l.id LEFT JOIN gu u ON u.link_id = l.id
            WHERE l.kind = 'story' AND l.partner_name IS NULL), '[]'::jsonb),
    'friends', (SELECT jsonb_build_object('claims', coalesce(p.claims, 0), 'buyers', coalesce(p.buyers, 0), 'orders', coalesce(p.orders, 0),
                  'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0),
                  'gift_used', coalesce((SELECT used FROM gu WHERE link_id IS NULL), 0),
                  'sharers', (SELECT count(*) FROM public.gift_links WHERE kind = 'friend'),
                  'receipts_sent', (SELECT count(*) FROM public.receipt_requests WHERE sent_at >= now() - make_interval(days => p_days)))
                FROM (SELECT 1) one LEFT JOIN per p ON p.link_id IS NULL))
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.partner_payouts) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'partner payouts exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.gift_report(p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH g AS (
    SELECT g.*, l.kind FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
     WHERE g.created_at >= now() - make_interval(days => p_days)
  ), buys AS (
    SELECT g.link_id, g.kind, g.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM g LEFT JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id
                AND i.status = 'completed' AND i.purchased_at >= g.created_at
     GROUP BY g.link_id, g.kind, g.customer_id
  ), used AS (
    SELECT g.link_id, coalesce(sum(a.amount), 0) AS used FROM g
      JOIN public.wallet_transactions t ON t.seller_id = g.seller_id AND t.transaction_type = 'credit'
       AND t.idempotency_key IN ('gift:story:' || g.id, 'referral:referee:' || g.referral_id)
      JOIN public.wallet_allocations a ON a.seller_id = t.seller_id AND a.credit_transaction_id = t.id
      JOIN public.wallet_transactions d ON d.id = a.transaction_id AND d.transaction_type = 'debit'
     GROUP BY g.link_id
  ), per AS (
    SELECT CASE WHEN b.kind = 'friend' THEN NULL ELSE b.link_id END AS link_id,
           count(*) AS claims, count(*) FILTER (WHERE b.orders > 0) AS buyers, sum(b.orders) AS orders,
           sum(b.revenue) AS revenue, sum(b.net_profit) AS net_profit
      FROM buys b GROUP BY 1
  ), gu AS (
    SELECT CASE WHEN l.kind = 'friend' THEN NULL ELSE u.link_id END AS link_id, sum(u.used) AS used
      FROM used u JOIN public.gift_links l ON l.id = u.link_id GROUP BY 1
  )
  SELECT jsonb_build_object('days', p_days,
    'links', coalesce((SELECT jsonb_agg(jsonb_build_object('id', l.id, 'code', l.code, 'title', l.title, 'channel', l.channel,
                'amount', l.gift_amount, 'days', l.gift_days, 'active', l.active, 'created_at', l.created_at, 'gate', l.gate,
                'claims', coalesce(p.claims, 0), 'buyers', coalesce(p.buyers, 0), 'orders', coalesce(p.orders, 0),
                'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0), 'gift_used', coalesce(u.used, 0))
                ORDER BY l.created_at DESC)
             FROM public.gift_links l LEFT JOIN per p ON p.link_id = l.id LEFT JOIN gu u ON u.link_id = l.id
            WHERE l.kind = 'story'), '[]'::jsonb),
    'friends', (SELECT jsonb_build_object('claims', coalesce(p.claims, 0), 'buyers', coalesce(p.buyers, 0), 'orders', coalesce(p.orders, 0),
                  'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0),
                  'gift_used', coalesce((SELECT used FROM gu WHERE link_id IS NULL), 0),
                  'sharers', (SELECT count(*) FROM public.gift_links WHERE kind = 'friend'),
                  'receipts_sent', (SELECT count(*) FROM public.receipt_requests WHERE sent_at >= now() - make_interval(days => p_days)))
                FROM (SELECT 1) one LEFT JOIN per p ON p.link_id IS NULL))
$function$;

DROP FUNCTION IF EXISTS public.partner_report();
DROP FUNCTION IF EXISTS public.record_partner_payout(uuid, numeric, text, text);
DROP FUNCTION IF EXISTS public.create_partner_link(text, text, numeric, numeric, integer, integer);
DROP TABLE IF EXISTS public.partner_payouts;
ALTER TABLE public.gift_links DROP CONSTRAINT IF EXISTS gift_links_partner_complete,
  DROP COLUMN IF EXISTS commission_days, DROP COLUMN IF EXISTS commission_pct, DROP COLUMN IF EXISTS partner_phone, DROP COLUMN IF EXISTS partner_name;
