-- +migrate Up
-- Store visits are not seller memberships. The principal remains the real team member.
-- Only an explicitly started, live local session may open the read-only store context.
CREATE TABLE app.kimia_store_visits (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 actor uuid NOT NULL, family uuid NOT NULL, seller uuid NOT NULL REFERENCES public.sellers(id),
 kind text NOT NULL CHECK(kind IN ('admin','lead','support')),
 entered_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 ended_at timestamptz, reason text CHECK(reason IN ('switch','return','logout')),
 CHECK((ended_at IS NULL)=(reason IS NULL))
);
CREATE UNIQUE INDEX kimia_visit_one_open ON app.kimia_store_visits(actor,family) WHERE ended_at IS NULL;
CREATE INDEX kimia_visit_recent ON app.kimia_store_visits(entered_at DESC);
ALTER TABLE app.kimia_store_visits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.kimia_store_visits FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;

-- Deliberately independent of current_seller_id to avoid recursion.
CREATE FUNCTION app.kimia_monitor_level(u uuid) RETURNS text
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE WHEN EXISTS(SELECT FROM public.platform_operators WHERE user_id=u) THEN 'admin'
 WHEN EXISTS(SELECT FROM app.support_leads WHERE user_id=u)
  AND NOT EXISTS(SELECT FROM app.kimia_team WHERE user_id=u AND NOT enabled) THEN 'lead' END
$$;
REVOKE ALL ON FUNCTION app.kimia_monitor_level(uuid) FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;

CREATE FUNCTION public.kimia_store_visit(p_op text,p_seller uuid DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.current_user_id(); f uuid:=nullif(app.current_claims()->>'session_family','')::uuid;
 k text; v uuid;
BEGIN
 IF u IS NULL OR f IS NULL OR app.current_claims() ? 'monitor_visit'
 OR NOT public.local_password_session_live(u,f) THEN RAISE EXCEPTION 'نشست ورود معتبر نیست.' USING ERRCODE='42501'; END IF;
 IF p_op NOT IN ('enter','return','logout') OR p_op IS NULL THEN RAISE EXCEPTION 'درخواست نامعتبر' USING ERRCODE='22023'; END IF;
 -- Serialize only this login family; never change another browser's selected store.
 PERFORM pg_advisory_xact_lock(hashtextextended(u::text||':'||f::text,0));
 IF p_op<>'enter' THEN
   UPDATE app.kimia_store_visits SET ended_at=clock_timestamp(),reason=p_op
    WHERE actor=u AND family=f AND ended_at IS NULL;
   RETURN NULL;
 END IF;
 IF p_seller IS NULL OR NOT EXISTS(SELECT FROM public.sellers WHERE id=p_seller AND status='active') THEN
   RAISE EXCEPTION 'کسب‌وکار فعال پیدا نشد.' USING ERRCODE='42501'; END IF;
 k:=app.kimia_monitor_level(u);
 IF k IS NULL AND app.claimed_membership_role()='support'
  AND EXISTS(SELECT FROM public.seller_members WHERE seller_id=p_seller AND user_id=u AND status='active' AND role='support') THEN k:='support'; END IF;
 IF k IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید.' USING ERRCODE='42501'; END IF;
 UPDATE app.kimia_store_visits SET ended_at=clock_timestamp(),reason='switch'
  WHERE actor=u AND family=f AND ended_at IS NULL;
 INSERT INTO app.kimia_store_visits(actor,family,seller,kind) VALUES(u,f,p_seller,k) RETURNING id INTO v;
 RETURN v;
END $$;

-- Only the read-only transaction created on the application server receives this internal claim.
-- Revalidate the audit row, actual identity, live session, live privilege and active seller on every transaction.
CREATE FUNCTION app.kimia_monitor_scope() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT v.seller FROM app.kimia_store_visits v JOIN public.sellers s ON s.id=v.seller AND s.status='active'
 WHERE current_setting('transaction_read_only')='on'
   AND app.current_claims()->>'kimia_team'='true'
   AND v.id::text=app.current_claims()->>'monitor_visit'
   AND v.seller::text=app.current_claims()->>'seller_id'
   AND v.actor=app.current_user_id()
   AND v.family::text=app.current_claims()->>'session_family'
   AND v.ended_at IS NULL AND v.kind IN ('admin','lead')
   AND app.kimia_monitor_level(v.actor)=v.kind
   AND public.local_password_session_live(v.actor,v.family)
$$;

CREATE FUNCTION public.kimia_store_visit_history() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.current_user_id(); f uuid:=nullif(app.current_claims()->>'session_family','')::uuid;
BEGIN
 IF app.current_claims() ? 'monitor_visit' OR app.kimia_monitor_level(u) IS NULL
 OR f IS NULL OR NOT public.local_password_session_live(u,f) THEN RAISE EXCEPTION 'دسترسی ندارید.' USING ERRCODE='42501'; END IF;
 RETURN coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.entered_at DESC) FROM (
   SELECT v.id,v.actor,coalesce(t.label,CASE WHEN v.kind='admin' THEN 'مدیر اپ' ELSE left(v.actor::text,8) END) AS name,
     v.kind,s.name AS store,v.entered_at,v.ended_at,v.reason,
     CASE WHEN v.ended_at IS NOT NULL THEN 'closed'
       WHEN public.local_password_session_live(v.actor,v.family) THEN 'open'
       ELSE 'expired' END AS state
   FROM app.kimia_store_visits v JOIN public.sellers s ON s.id=v.seller
   LEFT JOIN app.kimia_team t ON t.user_id=v.actor ORDER BY v.entered_at DESC LIMIT 100
 ) x),'[]'::jsonb);
END $$;

REVOKE ALL ON FUNCTION public.kimia_store_visit(text,uuid),public.kimia_store_visit_history(),app.kimia_monitor_scope()
 FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;
GRANT EXECUTE ON FUNCTION public.kimia_store_visit(text,uuid),public.kimia_store_visit_history() TO authenticated;
GRANT EXECUTE ON FUNCTION app.kimia_monitor_scope() TO authenticated,app_definer;

CREATE OR REPLACE FUNCTION app.current_seller_id()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
-- 0073: same answer as before (the claimed seller for a trusted server role or an active member, else NULL), worked out
-- once per transaction, identity and database role instead of in every policy check and row trigger (42,000 times for
-- 1,000 imported invoices). Transaction-local, keyed by a hash of the claims and the role setting, cleared with the
-- membership memo by any change to seller_members or sellers.
DECLARE
  v_claims  text := coalesce(nullif(current_setting('request.jwt.claim', true), ''), nullif(current_setting('request.jwt.claims', true), ''));
  v_key     text;
  v_memo    text := current_setting('app.seller_memo', true);
  v_claimed uuid;
  v         uuid;
BEGIN
  IF v_claims IS NULL THEN RETURN NULL; END IF;
  -- With the internal marker, never fall back to membership/trusted-role access or the old memo.
  IF v_claims::jsonb ? 'monitor_visit' THEN RETURN app.kimia_monitor_scope(); END IF;
  v_key := md5(v_claims || '|' || coalesce(current_setting('role', true), '')) || ':';
  IF v_memo IS NOT NULL AND left(v_memo, 33) = v_key THEN
    RETURN nullif(substr(v_memo, 34), '')::uuid;
  END IF;
  v_claimed := nullif(v_claims::jsonb ->> 'seller_id', '')::uuid;
  v := CASE WHEN v_claimed IS NULL THEN NULL
            WHEN app.is_trusted_server_role() THEN v_claimed
            WHEN app.claimed_membership_role() IS NOT NULL THEN v_claimed END;
  PERFORM set_config('app.seller_memo', v_key || coalesce(v::text, ''), true);
  RETURN v;
END
$function$;

CREATE OR REPLACE FUNCTION app.sees_owner_views() RETURNS boolean
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE WHEN app.current_claims() ? 'monitor_visit' THEN app.kimia_monitor_scope() IS NOT NULL
 ELSE coalesce(app.current_seller_role(),'') IN ('owner','support') END
$$;

-- Cache-free read-only goal plan. Existing writer and owner workflows are unchanged.
CREATE OR REPLACE FUNCTION public.goal_plan(p_as_of date, p_periods jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
DECLARE v_levers jsonb; v_out jsonb := '[]';  x jsonb;
BEGIN
  IF jsonb_typeof(p_periods) <> 'array' OR jsonb_array_length(p_periods) > 4 THEN RAISE EXCEPTION 'invalid periods' USING ERRCODE = '22023'; END IF;
  SELECT c.levers INTO v_levers FROM public.goal_levers_cache c
   WHERE c.as_of = p_as_of AND c.role = CASE WHEN app.sees_owner_views() THEN 'owner' ELSE 'staff' END
     AND c.computed_at > now() - interval '30 minutes';
  IF v_levers IS NULL THEN
    v_levers := public.goal_levers(p_as_of);
    IF current_setting('transaction_read_only') <> 'on' THEN PERFORM app.goal_levers_keep(p_as_of, v_levers); END IF;
  END IF;
  FOR x IN SELECT * FROM jsonb_array_elements(p_periods) LOOP
    v_out := v_out || jsonb_build_array(public.goal_period_status((x ->> 'horizon')::integer, (x ->> 'start')::date, (x ->> 'end')::date, p_as_of, v_levers));
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'periods', v_out);
END
$function$;

-- Selected store's service evidence, with no private coaching content or audit before/after fields.
CREATE FUNCTION public.kimia_monitor_service() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.kimia_monitor_scope();
BEGIN
 IF sid IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید.' USING ERRCODE='42501'; END IF;
 RETURN jsonb_build_object(
   'events',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.at DESC) FROM (
     SELECT a.seq,a.actor,coalesce(t.label,left(a.actor::text,8),'سامانه') AS name,
       a.actor_role AS role,a.action,a.entity,a.created_at AS at
     FROM public.audit_log a LEFT JOIN app.kimia_team t ON t.user_id=a.actor
     WHERE a.seller_id=sid ORDER BY a.seq DESC LIMIT 50
   ) x),'[]'::jsonb),
   'tasks',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.done_at DESC) FROM (
     SELECT l.id,l.task_key,l.period::text,l.done_at,l.minutes,l.note,
       coalesce(t.label,left(l.done_by::text,8)) AS name,l.done_by
     FROM public.support_task_log l LEFT JOIN app.kimia_team t ON t.user_id=l.done_by
     WHERE l.seller_id=sid ORDER BY l.done_at DESC LIMIT 50
   ) x),'[]'::jsonb),
   'coach', (SELECT jsonb_build_object('open',count(*) FILTER(WHERE reply IS NULL AND NOT revoked),
      'answered',count(*) FILTER(WHERE reply IS NOT NULL AND NOT revoked))
      FROM app.growth_requests WHERE seller=sid));
END $$;
REVOKE ALL ON FUNCTION public.kimia_monitor_service() FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;
GRANT EXECUTE ON FUNCTION public.kimia_monitor_service() TO authenticated;

CREATE OR REPLACE FUNCTION public.acc_profit_loss(p_from date, p_to date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v jsonb;
BEGIN
  -- Authorize only these two read reports, never the accounting write gate.
  IF app.kimia_monitor_scope() IS NULL THEN PERFORM app.acc_require_owner(); END IF;
  WITH t AS (
    SELECT a.code, a.name, a.type, a.kind,
           CASE WHEN a.type = 'income' THEN sum(l.credit) - sum(l.debit) ELSE sum(l.debit) - sum(l.credit) END AS amount
    FROM public.acc_lines l
    JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
    JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
    WHERE l.seller_id = v_seller AND e.entry_date BETWEEN p_from AND p_to AND a.type IN ('income', 'expense')
    GROUP BY a.code, a.name, a.type, a.kind
  )
  SELECT jsonb_build_object(
    'from', p_from, 'to', p_to,
    'income', coalesce((SELECT jsonb_agg(jsonb_build_object('code', code, 'name', name, 'amount', amount) ORDER BY code) FROM t WHERE type = 'income'), '[]'),
    'cost_of_sales', coalesce((SELECT sum(amount) FROM t WHERE kind = 'cogs'), 0),
    'expenses', coalesce((SELECT jsonb_agg(jsonb_build_object('code', code, 'name', name, 'amount', amount) ORDER BY code) FROM t WHERE type = 'expense' AND kind <> 'cogs'), '[]'),
    'total_income', coalesce((SELECT sum(amount) FROM t WHERE type = 'income'), 0),
    'gross_profit', coalesce((SELECT sum(amount) FROM t WHERE type = 'income'), 0) - coalesce((SELECT sum(amount) FROM t WHERE kind = 'cogs'), 0),
    'total_expenses', coalesce((SELECT sum(amount) FROM t WHERE type = 'expense' AND kind <> 'cogs'), 0),
    'net_profit', coalesce((SELECT sum(amount) FROM t WHERE type = 'income'), 0) - coalesce((SELECT sum(amount) FROM t WHERE type = 'expense'), 0),
    'rule', 'income - cost of goods sold = gross profit; - expenses = net profit (accrual: dated by the entry date)')
  INTO v;
  RETURN v;
END $$;

CREATE OR REPLACE FUNCTION public.acc_trial_balance(p_to date)
RETURNS TABLE (account_id uuid, code text, name text, type text, kind text, active boolean, debit numeric, credit numeric, balance numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  -- Authorize only these two read reports, never the accounting write gate.
  IF app.kimia_monitor_scope() IS NULL THEN PERFORM app.acc_require_owner(); END IF;
  RETURN QUERY
  SELECT a.id, a.code, a.name, a.type, a.kind, a.active, coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0),
         CASE WHEN a.type IN ('asset', 'expense') THEN coalesce(sum(l.debit), 0) - coalesce(sum(l.credit), 0)
              ELSE coalesce(sum(l.credit), 0) - coalesce(sum(l.debit), 0) END
  FROM public.acc_accounts a
  LEFT JOIN (public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id AND e.entry_date <= p_to)
    ON l.seller_id = a.seller_id AND l.account_id = a.id
  WHERE a.seller_id = v_seller
  GROUP BY a.id, a.code, a.name, a.type, a.kind, a.active
  ORDER BY a.code;
END $$;

-- +migrate Down
DO $$ BEGIN RAISE EXCEPTION 'Back up visit history before intentional rollback'; END $$;
