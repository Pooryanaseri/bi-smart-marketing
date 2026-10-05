-- =============================================================================
-- 20261005000010_audit_log
-- General, tamper-evident audit log (review M-06; CLAUDE.md GR-09, kit GR-08).
--
-- * audit_log is append-only: no UPDATE/DELETE/TRUNCATE for anyone (a trigger
--   blocks even the table owner / superuser); readable only by the seller's
--   OWNER (membership-checked role, migration 0009).
-- * Rows are written by AFTER triggers, so no code path can skip them:
--     campaigns           create + every workflow / content change
--     messaging_settings  kill switch, caps, thresholds
--     analytics_settings  analytic thresholds
--     events_calendar     the real dates that justify deadlines (GR-05)
--     seller_members      who may act for the seller, and as what
--     sellers             seller status (suspension)
--   Consent changes already have their own history (consent_events, 0009).
-- * PII minimisation: each trigger records only an explicit column list.
-- * Tamper evidence: per seller, every row stores seq, prev_hash and
--   hash = sha256(prev_hash | seq | action | entity | entity_id | actor |
--   actor_role | before | after | created_at). app.verify_audit_chain()
--   recomputes the chain and reports the first broken row.
-- * actor = token subject; actor_role = owner/staff (from membership), the
--   server role (app_worker/app_definer) or 'system' (platform/migrations).
-- * campaigns.created_by now defaults to the acting user.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.audit_log (
  id          uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  seq         bigint NOT NULL CHECK (seq > 0),
  action      text NOT NULL CHECK (action ~ '^[a-z_]+\.[a-z_]+$'),
  entity      text NOT NULL,
  entity_id   uuid,
  actor       uuid,
  actor_role  text NOT NULL,
  before      jsonb,
  after       jsonb,
  created_at  timestamptz NOT NULL DEFAULT now(),
  prev_hash   text,
  hash        text NOT NULL,
  CONSTRAINT audit_log_seller_seq_key UNIQUE (seller_id, seq)
);
CREATE INDEX idx_audit_log_seller_created ON public.audit_log (seller_id, created_at DESC);
CREATE INDEX idx_audit_log_seller_entity ON public.audit_log (seller_id, entity, entity_id);

ALTER TABLE public.audit_log ENABLE ROW LEVEL SECURITY;
CREATE POLICY audit_log_owner_select ON public.audit_log FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
REVOKE ALL ON public.audit_log FROM anon, authenticated;
GRANT SELECT ON public.audit_log TO authenticated;

-- Append-only, for everyone (including the owner and superusers).
CREATE FUNCTION app.audit_log_immutable() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'audit_log is append-only (% refused)', TG_OP USING ERRCODE = '42501';
END
$$;
REVOKE ALL ON FUNCTION app.audit_log_immutable() FROM PUBLIC;
CREATE TRIGGER audit_log_no_update_delete BEFORE UPDATE OR DELETE ON public.audit_log
  FOR EACH ROW EXECUTE FUNCTION app.audit_log_immutable();
CREATE TRIGGER audit_log_no_truncate BEFORE TRUNCATE ON public.audit_log
  FOR EACH STATEMENT EXECUTE FUNCTION app.audit_log_immutable();

CREATE FUNCTION app.audit_hash(p_prev text, p_seq bigint, p_action text, p_entity text, p_entity_id uuid,
                               p_actor uuid, p_actor_role text, p_before jsonb, p_after jsonb, p_at timestamptz)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT encode(sha256(convert_to(concat_ws('|',
    coalesce(p_prev, ''), p_seq::text, p_action, p_entity, coalesce(p_entity_id::text, ''),
    coalesce(p_actor::text, ''), p_actor_role, coalesce(p_before::text, ''), coalesce(p_after::text, ''),
    to_char(p_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US')), 'UTF8')), 'hex')
$$;
REVOKE ALL ON FUNCTION app.audit_hash(text, bigint, text, text, uuid, uuid, text, jsonb, jsonb, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.audit_hash(text, bigint, text, text, uuid, uuid, text, jsonb, jsonb, timestamptz) TO authenticated;

-- Appends one chained row. Serialised per seller so seq/prev_hash never race.
CREATE FUNCTION app.audit_append(p_seller uuid, p_action text, p_entity text, p_entity_id uuid,
                                 p_before jsonb, p_after jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_last  record;
  v_seq   bigint;
  v_at    timestamptz := now();
  v_actor uuid;
  v_role  text;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('audit_log:' || p_seller::text));
  BEGIN
    v_actor := app.current_user_id();
    v_role := CASE
      WHEN app.is_trusted_server_role() THEN current_setting('role', true)
      WHEN v_actor IS NULL THEN 'system'
      ELSE coalesce(app.current_seller_role(), 'none')
    END;
  EXCEPTION WHEN invalid_text_representation THEN
    v_actor := NULL;                        -- malformed subject: still audit, flagged
    v_role := 'invalid_subject';
  END;
  SELECT seq, hash INTO v_last FROM public.audit_log
   WHERE seller_id = p_seller ORDER BY seq DESC LIMIT 1;
  v_seq := coalesce(v_last.seq, 0) + 1;
  INSERT INTO public.audit_log (seller_id, seq, action, entity, entity_id, actor, actor_role, before, after,
                                created_at, prev_hash, hash)
  VALUES (p_seller, v_seq, p_action, p_entity, p_entity_id, v_actor, v_role, p_before, p_after, v_at, v_last.hash,
          app.audit_hash(v_last.hash, v_seq, p_action, p_entity, p_entity_id, v_actor, v_role, p_before, p_after, v_at));
END
$$;
REVOKE ALL ON FUNCTION app.audit_append(uuid, text, text, uuid, jsonb, jsonb) FROM PUBLIC;

-- Generic row trigger. TG_ARGV: [0] entity name, [1] column holding the seller id,
-- [2] comma-separated column allow-list (nothing else is ever copied).
CREATE FUNCTION app.audit_row() RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_cols   text[] := string_to_array(TG_ARGV[2], ',');
  v_before jsonb;
  v_after  jsonb;
  v_row    jsonb := to_jsonb(CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END);
  v_action text;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    SELECT jsonb_object_agg(key, value) INTO v_before FROM jsonb_each(to_jsonb(OLD)) WHERE key = ANY (v_cols);
  END IF;
  IF TG_OP <> 'DELETE' THEN
    SELECT jsonb_object_agg(key, value) INTO v_after FROM jsonb_each(to_jsonb(NEW)) WHERE key = ANY (v_cols);
  END IF;
  IF TG_OP = 'UPDATE' AND v_before IS NOT DISTINCT FROM v_after THEN
    RETURN NULL;                            -- nothing audited changed
  END IF;
  v_action := TG_ARGV[0] || '.' || CASE
    WHEN TG_OP = 'INSERT' THEN 'created'
    WHEN TG_OP = 'DELETE' THEN 'deleted'
    WHEN v_before ? 'status' AND v_before -> 'status' IS DISTINCT FROM v_after -> 'status' THEN 'status_changed'
    ELSE 'updated' END;
  PERFORM app.audit_append((v_row ->> TG_ARGV[1])::uuid, v_action, TG_ARGV[0],
                           CASE WHEN v_row ? 'id' THEN (v_row ->> 'id')::uuid END, v_before, v_after);
  RETURN NULL;
END
$$;
REVOKE ALL ON FUNCTION app.audit_row() FROM PUBLIC;

CREATE TRIGGER campaigns_audit AFTER INSERT OR UPDATE OR DELETE ON public.campaigns
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('campaign', 'seller_id',
  'name,objective,status,decision_note,approved_by,requires_approval,incentive_type,incentive_discount_pct,budget,success_kpi,control_group_pct,attribution_window_days,channel,calendar_event_id,is_sensitive,message,starts_at');
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR UPDATE OR DELETE ON public.messaging_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id',
  'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size');
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR UPDATE OR DELETE ON public.analytics_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id',
  'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock');
CREATE TRIGGER events_calendar_audit AFTER INSERT OR UPDATE OR DELETE ON public.events_calendar
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('calendar_event', 'seller_id', 'title,event_date,end_date,type');
CREATE TRIGGER seller_members_audit AFTER INSERT OR UPDATE OR DELETE ON public.seller_members
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('membership', 'seller_id', 'user_id,role,status,is_default');
CREATE TRIGGER sellers_audit AFTER INSERT OR UPDATE ON public.sellers
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('seller', 'id', 'name,status');

-- Recompute the caller's chain (RLS limits it to the owner's own seller).
CREATE FUNCTION public.verify_audit_chain()
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH ordered AS (
    SELECT a.*, lag(a.hash) OVER (PARTITION BY a.seller_id ORDER BY a.seq) AS expected_prev,
           lag(a.seq) OVER (PARTITION BY a.seller_id ORDER BY a.seq) AS prev_seq
    FROM public.audit_log a
  ), checked AS (
    SELECT o.seller_id, o.seq,
           (o.prev_hash IS NOT DISTINCT FROM o.expected_prev)
           AND o.seq = coalesce(o.prev_seq, 0) + 1
           AND o.hash = app.audit_hash(o.prev_hash, o.seq, o.action, o.entity, o.entity_id, o.actor, o.actor_role,
                                       o.before, o.after, o.created_at) AS ok
    FROM ordered o
  )
  SELECT jsonb_build_object(
    'rows', count(*),
    'ok', coalesce(bool_and(ok), true),
    'first_broken_seq', min(seq) FILTER (WHERE NOT ok))
  FROM checked
$$;
REVOKE ALL ON FUNCTION public.verify_audit_chain() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_audit_chain() TO authenticated;

-- created_by is the acting user (column is not client-insertable, see 0008 grants).
ALTER TABLE public.campaigns ALTER COLUMN created_by SET DEFAULT app.current_user_id();

-- +migrate Down

-- Dropping the table destroys the audit trail: refuse unless explicitly accepted
-- (export first: COPY public.audit_log TO ...; then down --allow-data-loss).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.audit_log)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0010: audit_log has rows (export it, then use --allow-data-loss)';
  END IF;
END $$;

ALTER TABLE public.campaigns ALTER COLUMN created_by DROP DEFAULT;
DROP FUNCTION IF EXISTS public.verify_audit_chain();
DROP TRIGGER IF EXISTS sellers_audit ON public.sellers;
DROP TRIGGER IF EXISTS seller_members_audit ON public.seller_members;
DROP TRIGGER IF EXISTS events_calendar_audit ON public.events_calendar;
DROP TRIGGER IF EXISTS analytics_settings_audit ON public.analytics_settings;
DROP TRIGGER IF EXISTS messaging_settings_audit ON public.messaging_settings;
DROP TRIGGER IF EXISTS campaigns_audit ON public.campaigns;
DROP FUNCTION IF EXISTS app.audit_row();
DROP FUNCTION IF EXISTS app.audit_append(uuid, text, text, uuid, jsonb, jsonb);
DROP FUNCTION IF EXISTS app.audit_hash(text, bigint, text, text, uuid, uuid, text, jsonb, jsonb, timestamptz);
DROP TRIGGER IF EXISTS audit_log_no_truncate ON public.audit_log;
DROP TRIGGER IF EXISTS audit_log_no_update_delete ON public.audit_log;
DROP FUNCTION IF EXISTS app.audit_log_immutable();
DROP POLICY IF EXISTS audit_log_owner_select ON public.audit_log;
DROP TABLE IF EXISTS public.audit_log;
