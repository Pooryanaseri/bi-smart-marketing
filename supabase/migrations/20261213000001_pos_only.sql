-- +migrate Up
ALTER TABLE public.seller_members ADD COLUMN IF NOT EXISTS pos_only boolean NOT NULL DEFAULT false;
GRANT UPDATE (pos_only) ON public.seller_members TO app_definer;
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE OR REPLACE FUNCTION public.team_set_pos_only(p_user uuid, p_on boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE sid uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  UPDATE public.seller_members SET pos_only = p_on
    WHERE seller_id = sid AND user_id = p_user AND role = 'staff' AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'کارمند فعال پیدا نشد.' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(sid, CASE WHEN p_on THEN 'team.pos_only_on' ELSE 'team.pos_only_off' END, 'team', p_user, NULL, NULL);
END
$$;
ALTER FUNCTION public.team_set_pos_only(uuid,boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.team_set_pos_only(uuid,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.team_set_pos_only(uuid,boolean) TO authenticated;
REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.team_set_pos_only(uuid,boolean);
ALTER TABLE public.seller_members DROP COLUMN IF EXISTS pos_only;
