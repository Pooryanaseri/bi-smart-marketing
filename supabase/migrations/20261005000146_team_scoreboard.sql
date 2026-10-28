-- =============================================================================
-- 20261005000146_team_scoreboard
-- «تیم فروش»: each member's share of the month's net profit and goal, and how
-- they sell — from invoices.recorded_by (0096), valid invoices only (GR-08).
-- - seller_members.display_name: what the owner calls a member on the board
--   («علی»); public.set_member_display_name(user, name), owner only, audited.
-- - public.team_scoreboard(from, to): per member who recorded sales in the
--   period: invoices, revenue, net profit, share of the store's net profit,
--   average invoice, share of invoices with a known customer, the till add-on
--   question (shown / accepted, 0132), and manual discounts given (amount and
--   share of revenue). Sales recorded by no member (file imports, jobs, shop
--   integrations) form one «system» row. The owner sees every row; any other
--   member sees only their own.
-- Down: drops the function and the column (names are lost; a setting).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.seller_members ADD COLUMN display_name text
  CONSTRAINT seller_members_display_name_check CHECK (char_length(btrim(display_name)) BETWEEN 1 AND 40);
DROP TRIGGER seller_members_audit ON public.seller_members;
CREATE TRIGGER seller_members_audit AFTER INSERT OR DELETE OR UPDATE ON public.seller_members FOR EACH ROW
  EXECUTE FUNCTION app.audit_row('membership', 'seller_id', 'user_id,role,status,is_default,display_name');
GRANT SELECT, UPDATE (display_name) ON public.seller_members TO app_definer;
CREATE POLICY seller_members_definer_select ON public.seller_members FOR SELECT TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY seller_members_definer_name ON public.seller_members FOR UPDATE TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));

CREATE OR REPLACE FUNCTION public.set_member_display_name(p_user uuid, p_name text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه نام اعضا را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  UPDATE public.seller_members SET display_name = nullif(btrim(left(coalesce(p_name, ''), 40)), '')
   WHERE seller_id = v_seller AND user_id = p_user;
  IF NOT FOUND THEN RAISE EXCEPTION 'عضو پیدا نشد.' USING ERRCODE = 'P0002'; END IF;
END
$function$;
ALTER FUNCTION public.set_member_display_name(uuid, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_member_display_name(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_member_display_name(uuid, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.team_scoreboard(p_from date, p_to date)
 RETURNS TABLE(user_id uuid, display_name text, role text, is_me boolean, invoices integer, revenue numeric, net_profit numeric,
               profit_share numeric, avg_invoice numeric, identified_share numeric, addons_shown integer, addons_accepted integer,
               manual_discount numeric, discount_share numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH inv AS (
    SELECT i.id, i.customer_id, i.total_amount, i.net_profit, i.discount_amount,
           CASE WHEN m.user_id IS NOT NULL THEN r.recorded_by END AS member
      FROM public.v_valid_invoices i
      JOIN public.invoices r ON r.seller_id = i.seller_id AND r.id = i.id          -- the view predates recorded_by
      LEFT JOIN public.seller_members m ON m.seller_id = r.seller_id AND m.user_id = r.recorded_by
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_from) AND i.purchased_at < app.day_start(p_to + 1)
  ), lines AS (    -- discounts given on the lines by hand (the invoice's own discount is counted once, above)
    SELECT it.invoice_id, sum(it.discount_amount) AS d FROM public.invoice_items it WHERE it.invoice_id IN (SELECT id FROM inv) GROUP BY 1
  ), ad AS (
    SELECT a.invoice_id, count(*) AS shown, count(*) FILTER (WHERE a.accepted) AS accepted FROM public.till_addons a
     WHERE a.invoice_id IN (SELECT id FROM inv) GROUP BY 1
  ), per AS (
    SELECT inv.member, count(*)::integer AS invoices, sum(inv.total_amount) AS revenue, sum(inv.net_profit) AS net_profit,
           count(*) FILTER (WHERE inv.customer_id IS NOT NULL)::numeric / count(*) AS identified,
           coalesce(sum(ad.shown), 0)::integer AS shown, coalesce(sum(ad.accepted), 0)::integer AS accepted,
           sum(inv.discount_amount + coalesce(lines.d, 0)) AS discount
      FROM inv LEFT JOIN lines ON lines.invoice_id = inv.id LEFT JOIN ad ON ad.invoice_id = inv.id
     GROUP BY inv.member
  ), tot AS (SELECT sum(net_profit) AS np FROM per)
  SELECT per.member, m.display_name, m.role, per.member = app.current_user_id(), per.invoices, round(per.revenue), round(per.net_profit),
         CASE WHEN tot.np > 0 THEN round(per.net_profit / tot.np, 4) END, round(per.revenue / per.invoices), round(per.identified, 4),
         per.shown, per.accepted, round(per.discount), CASE WHEN per.revenue > 0 THEN round(per.discount / (per.revenue + per.discount), 4) END
    FROM per CROSS JOIN tot
    LEFT JOIN public.seller_members m ON m.seller_id = app.current_seller_id() AND m.user_id = per.member
   WHERE coalesce(app.current_seller_role(), '') = 'owner' OR per.member = app.current_user_id()
   ORDER BY per.member IS NULL, per.net_profit DESC
$function$;
REVOKE ALL ON FUNCTION public.team_scoreboard(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.team_scoreboard(date, date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.team_scoreboard(date, date);
DROP FUNCTION IF EXISTS public.set_member_display_name(uuid, text);
DROP POLICY IF EXISTS seller_members_definer_name ON public.seller_members;
DROP POLICY IF EXISTS seller_members_definer_select ON public.seller_members;
REVOKE SELECT, UPDATE (display_name) ON public.seller_members FROM app_definer;
DROP TRIGGER seller_members_audit ON public.seller_members;
CREATE TRIGGER seller_members_audit AFTER INSERT OR DELETE OR UPDATE ON public.seller_members FOR EACH ROW
  EXECUTE FUNCTION app.audit_row('membership', 'seller_id', 'user_id,role,status,is_default');
ALTER TABLE public.seller_members DROP COLUMN IF EXISTS display_name;
