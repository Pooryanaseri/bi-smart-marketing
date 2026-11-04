-- =============================================================================
-- 20261005000131_call_list
-- «۵ تماس امروز»: a personal call to a regular who is late beats any message.
-- - public.call_list(as_of, limit): the store's regulars (2+ purchases) who are
--   past 1.5x their usual interval but not yet 4x, who agreed to marketing
--   (marketing_consent, not archived, not erased) and have a phone, not called
--   in the last 14 days and not «not interested» in the last 90; ranked by the
--   year's spending times the churn probability. Each row carries its evidence
--   (days since the last purchase, the usual interval, the year's spending and
--   net profit, the favourite category) (GR-09).
-- - call_logs + public.record_call(customer, outcome, note, key): one tap after
--   the call (idempotency_key per tap).
-- - public.call_results(days): calls, reached, and who bought within 14 days of
--   the call with the net profit of those purchases. Not incremental (no control
--   group): the page says so.
-- Down: refused while call logs exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.call_logs (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  customer_id     uuid NOT NULL,
  outcome         text NOT NULL CONSTRAINT call_logs_outcome_check
    CHECK (outcome IN ('will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number')),
  note            text CONSTRAINT call_logs_note_check CHECK (char_length(note) <= 300),
  called_by       uuid,
  called_at       timestamptz NOT NULL DEFAULT now(),
  idempotency_key text NOT NULL,
  CONSTRAINT call_logs_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT call_logs_idempotency UNIQUE (seller_id, idempotency_key)
);
COMMENT ON TABLE public.call_logs IS 'what came of a call from «۵ تماس امروز» (0131)';
CREATE INDEX idx_call_logs_seller_customer ON public.call_logs (seller_id, customer_id, called_at);
CREATE INDEX idx_call_logs_seller_called ON public.call_logs (seller_id, called_at);
ALTER TABLE public.call_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY call_logs_tenant_select ON public.call_logs FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY call_logs_definer_tenant ON public.call_logs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.call_logs FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.call_logs TO authenticated;
GRANT SELECT, INSERT ON public.call_logs TO app_definer;
CREATE TRIGGER call_logs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.call_logs
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  WHERE r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;
REVOKE ALL ON FUNCTION public.call_list(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.call_list(date, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_call(p_customer uuid, p_outcome text, p_note text, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_id uuid;
BEGIN
  IF p_outcome NOT IN ('will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number') THEN
    RAISE EXCEPTION 'نتیجه تماس نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 200 THEN RAISE EXCEPTION 'invalid idempotency key' USING ERRCODE = '22023'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = p_customer AND erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.call_logs (seller_id, customer_id, outcome, note, called_by, idempotency_key)
  VALUES (v_seller, p_customer, p_outcome, nullif(left(btrim(coalesce(p_note, '')), 300), ''), app.current_user_id(), p_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  RETURN coalesce(v_id, (SELECT id FROM public.call_logs WHERE seller_id = v_seller AND idempotency_key = p_key));
END
$function$;
ALTER FUNCTION public.record_call(uuid, text, text, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.record_call(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_call(uuid, text, text, text) TO authenticated;

-- what the calls led to: purchases within 14 days of a call (not incremental: no control group)
CREATE OR REPLACE FUNCTION public.call_results(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH c AS (
    SELECT DISTINCT ON (l.customer_id) l.customer_id, l.called_at, l.outcome FROM public.call_logs l
     WHERE l.called_at >= now() - make_interval(days => p_days) AND l.outcome <> 'no_answer'
     ORDER BY l.customer_id, l.called_at
  ), b AS (
    SELECT c.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM c LEFT JOIN public.v_valid_invoices i ON i.customer_id = c.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.called_at AND i.purchased_at < c.called_at + interval '14 days'
     GROUP BY c.customer_id
  )
  SELECT jsonb_build_object('days', p_days,
    'calls', (SELECT count(*) FROM public.call_logs WHERE called_at >= now() - make_interval(days => p_days)),
    'reached', (SELECT count(*) FROM c),
    'buyers', (SELECT count(*) FROM b WHERE orders > 0),
    'revenue', (SELECT coalesce(sum(revenue), 0) FROM b),
    'net_profit', (SELECT coalesce(sum(net_profit), 0) FROM b))
$function$;
REVOKE ALL ON FUNCTION public.call_results(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.call_results(integer) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.call_logs) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'call logs exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.call_results(integer);
DROP FUNCTION IF EXISTS public.record_call(uuid, text, text, text);
DROP FUNCTION IF EXISTS public.call_list(date, integer);
DROP TABLE IF EXISTS public.call_logs;
