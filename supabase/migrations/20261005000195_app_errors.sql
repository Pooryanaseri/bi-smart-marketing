-- =============================================================================
-- 20261005000195_app_errors
-- Server errors in one place (the app's own, not a store's data): Next.js
-- reports every error of a request (instrumentation.ts onRequestError); each is
-- kept grouped by its fingerprint (the route and the error's first line, with
-- digits masked) per hour — how many, first and last seen, the kind (page,
-- action, route), the route, the masked message, Next's digest. No request
-- body, no user, no store, no customer data.
-- - public.record_app_error(...): the app's public actions role only; kept 30
--   days.
-- - public.app_errors_recent(minutes): the health-check job (app_worker): new
--   errors for its ops alert.
-- - public.operator_app_errors(hours): the operator's list in /admin.
-- RLS: no app role reads or writes the table directly.
-- Down: dropped (the log only).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.app_errors (
  fingerprint  text NOT NULL CHECK (fingerprint ~ '^[0-9a-f]{16,64}$'),
  hour         timestamptz NOT NULL,
  kind         text NOT NULL CHECK (kind IN ('page', 'action', 'route', 'other')),
  route        text NOT NULL CHECK (length(route) <= 200),
  message      text NOT NULL CHECK (length(message) <= 300),
  digest       text CHECK (length(digest) <= 64),
  count        integer NOT NULL DEFAULT 1 CHECK (count > 0),
  first_seen   timestamptz NOT NULL DEFAULT now(),
  last_seen    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (fingerprint, hour)
);
COMMENT ON TABLE public.app_errors IS 'server errors grouped by fingerprint per hour (0195): the app''s own log, no customer or store data';
CREATE INDEX idx_app_errors_last_seen ON public.app_errors (last_seen);
ALTER TABLE public.app_errors ENABLE ROW LEVEL SECURITY;
CREATE POLICY app_errors_none ON public.app_errors FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
REVOKE ALL ON public.app_errors FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.record_app_error(p_fingerprint text, p_kind text, p_route text, p_message text, p_digest text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  INSERT INTO public.app_errors (fingerprint, hour, kind, route, message, digest)
  VALUES (p_fingerprint, date_trunc('hour', now()), CASE WHEN p_kind IN ('page', 'action', 'route') THEN p_kind ELSE 'other' END,
          left(coalesce(p_route, ''), 200), left(regexp_replace(coalesce(p_message, ''), '[0-9]{3,}', '#', 'g'), 300), left(p_digest, 64))
  ON CONFLICT (fingerprint, hour) DO UPDATE SET count = public.app_errors.count + 1, last_seen = now(),
    digest = coalesce(EXCLUDED.digest, public.app_errors.digest);
  -- 30 days kept (cheap: an index on last_seen, at most a few rows a call)
  DELETE FROM public.app_errors WHERE ctid IN (SELECT ctid FROM public.app_errors WHERE last_seen < now() - interval '30 days' LIMIT 100);
END
$function$;
REVOKE ALL ON FUNCTION public.record_app_error(text, text, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_app_error(text, text, text, text, text) TO app_public_actions;

CREATE FUNCTION public.app_errors_recent(p_minutes integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('errors', coalesce(sum(e.count), 0), 'kinds', count(*),
    'top', coalesce((SELECT jsonb_agg(jsonb_build_object('route', x.route, 'message', x.message, 'count', x.count) ORDER BY x.count DESC)
                       FROM (SELECT route, message, sum(count) AS count FROM public.app_errors
                              WHERE last_seen > now() - make_interval(mins => greatest(p_minutes, 1)) GROUP BY 1, 2 ORDER BY 3 DESC LIMIT 3) x), '[]'))
    FROM public.app_errors e WHERE e.last_seen > now() - make_interval(mins => greatest(p_minutes, 1))
$function$;
REVOKE ALL ON FUNCTION public.app_errors_recent(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.app_errors_recent(integer) TO app_worker;

CREATE FUNCTION public.operator_app_errors(p_hours integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT coalesce(jsonb_agg(x ORDER BY x.last_seen DESC), '[]') FROM (
    SELECT fingerprint, kind, route, message, max(digest) AS digest, sum(count) AS count, min(first_seen) AS first_seen, max(last_seen) AS last_seen
      FROM public.app_errors WHERE last_seen > now() - make_interval(hours => least(greatest(p_hours, 1), 720))
     GROUP BY 1, 2, 3, 4 ORDER BY max(last_seen) DESC LIMIT 50) x);
END
$function$;
REVOKE ALL ON FUNCTION public.operator_app_errors(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_app_errors(integer) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.operator_app_errors(integer);
DROP FUNCTION IF EXISTS public.app_errors_recent(integer);
DROP FUNCTION IF EXISTS public.record_app_error(text, text, text, text, text);
DROP TABLE IF EXISTS public.app_errors;
