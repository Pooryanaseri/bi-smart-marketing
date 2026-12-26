-- +migrate Up
CREATE TABLE public.outreach_hosts(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 label text NOT NULL CHECK(length(btrim(label)) BETWEEN 2 AND 80),
 route text NOT NULL CHECK(route IN ('local','partner','social','community','search')),
 stage text NOT NULL CHECK(stage IN ('candidate','asked','agreed','declined')),
 due date, note text NOT NULL DEFAULT '' CHECK(length(note)<=160),
 updated_at timestamptz NOT NULL DEFAULT now());
CREATE UNIQUE INDEX host_unique ON public.outreach_hosts(seller_id,route,lower(btrim(label)));
ALTER TABLE public.outreach_hosts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.outreach_hosts FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(label,route,stage,due,note),UPDATE(stage,due,note,updated_at) ON public.outreach_hosts TO authenticated;
CREATE POLICY outreach_owner ON public.outreach_hosts FOR ALL TO authenticated USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE TRIGGER outreach_guard BEFORE INSERT OR UPDATE OR DELETE ON public.outreach_hosts FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER outreach_tenant BEFORE INSERT OR UPDATE ON public.outreach_hosts FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER outreach_audit AFTER INSERT OR UPDATE ON public.outreach_hosts FOR EACH ROW EXECUTE FUNCTION app.audit_row('outreach_hosts','seller_id','id,route,stage,due');
ALTER TABLE public.hub_pages ADD COLUMN prior_route uuid,
 ADD COLUMN creative_cost bigint NOT NULL DEFAULT 0 CHECK(creative_cost BETWEEN 0 AND 1000000000000),
 ADD COLUMN credit_cost bigint NOT NULL DEFAULT 0 CHECK(credit_cost BETWEEN 0 AND 1000000000000),
 ADD CONSTRAINT hub_same_store UNIQUE(seller_id,id),
 ADD CONSTRAINT previous_version FOREIGN KEY(seller_id,prior_route) REFERENCES public.hub_pages(seller_id,id);
CREATE UNIQUE INDEX hub_next_version ON public.hub_pages(prior_route) WHERE prior_route IS NOT NULL;
GRANT INSERT(prior_route),UPDATE(creative_cost,credit_cost) ON public.hub_pages TO authenticated;
CREATE OR REPLACE FUNCTION app.acquisition_by_channel(p_from date, p_to date)
RETURNS TABLE(channel text, new_customers integer, spend numeric, spend_entered numeric, referral_rewards numeric, customer_ids uuid[])
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH firsts AS (
    SELECT v.customer_id, min(v.purchased_at) AS first_at
    FROM public.v_valid_invoices v
    WHERE v.status = 'completed' AND v.customer_id IS NOT NULL AND v.purchased_at < app.day_start(p_to)
    GROUP BY v.customer_id
  ), news AS (
    SELECT coalesce(cu.acquisition_channel, CASE WHEN cu.referred_by_customer_id IS NOT NULL THEN 'referral' END, 'unknown') AS channel,
           f.customer_id
    FROM firsts f JOIN public.customers cu ON cu.id = f.customer_id
    WHERE f.first_at >= app.day_start(p_from)
  ), manual AS (
    SELECT s.channel,
           sum(s.amount * ((least(s.period_end, p_to - 1) - greatest(s.period_start, p_from) + 1)::numeric
                           / (s.period_end - s.period_start + 1))) AS amount
    FROM public.acquisition_spend s
    WHERE s.period_end >= p_from AND s.period_start < p_to
    GROUP BY s.channel
  ), entered AS (
    SELECT x.channel,sum(x.amount) amount FROM (
      SELECT * FROM manual UNION ALL
      SELECT h.channel, (h.spend+h.creative_cost+h.credit_cost)::numeric FROM public.hub_pages h
      WHERE h.linked_cost AND h.spend IS NOT NULL AND h.posted_at>=app.day_start(p_from) AND h.posted_at<app.day_start(p_to)
    ) x GROUP BY x.channel
  ), rewards AS (
    SELECT 'referral'::text AS channel,
           coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS amount
    FROM public.referral_logs rl
    WHERE rl.status <> 'rejected' AND rl.created_at >= app.day_start(p_from) AND rl.created_at < app.day_start(p_to)
  ), chans AS (
    SELECT n.channel FROM news n UNION SELECT e.channel FROM entered e UNION SELECT r.channel FROM rewards r WHERE r.amount > 0
  )
  SELECT c.channel,
         (SELECT count(*) FROM news n WHERE n.channel = c.channel)::integer,
         round(coalesce(e.amount, 0) + coalesce(r.amount, 0), 0), round(coalesce(e.amount, 0), 0), round(coalesce(r.amount, 0), 0),
         coalesce((SELECT array_agg(n.customer_id ORDER BY n.customer_id) FROM news n WHERE n.channel = c.channel), '{}')
  FROM chans c
  LEFT JOIN entered e ON e.channel = c.channel
  LEFT JOIN rewards r ON r.channel = c.channel
$$;

-- +migrate Down
DO $$ BEGIN IF EXISTS(SELECT FROM public.outreach_hosts) OR EXISTS(SELECT FROM public.hub_pages WHERE prior_route IS NOT NULL OR creative_cost<>0 OR credit_cost<>0) THEN
 RAISE EXCEPTION 'Cannot remove recorded outreach history or expenses'; END IF; END $$;
CREATE OR REPLACE FUNCTION app.acquisition_by_channel(p_from date, p_to date)
RETURNS TABLE(channel text, new_customers integer, spend numeric, spend_entered numeric, referral_rewards numeric, customer_ids uuid[])
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH firsts AS (
    SELECT v.customer_id, min(v.purchased_at) AS first_at
    FROM public.v_valid_invoices v
    WHERE v.status = 'completed' AND v.customer_id IS NOT NULL AND v.purchased_at < app.day_start(p_to)
    GROUP BY v.customer_id
  ), news AS (
    SELECT coalesce(cu.acquisition_channel, CASE WHEN cu.referred_by_customer_id IS NOT NULL THEN 'referral' END, 'unknown') AS channel,
           f.customer_id
    FROM firsts f JOIN public.customers cu ON cu.id = f.customer_id
    WHERE f.first_at >= app.day_start(p_from)
  ), manual AS (
    SELECT s.channel,
           sum(s.amount * ((least(s.period_end, p_to - 1) - greatest(s.period_start, p_from) + 1)::numeric
                           / (s.period_end - s.period_start + 1))) AS amount
    FROM public.acquisition_spend s
    WHERE s.period_end >= p_from AND s.period_start < p_to
    GROUP BY s.channel
  ), entered AS (
    SELECT x.channel,sum(x.amount) amount FROM (
      SELECT * FROM manual UNION ALL
      SELECT h.channel, h.spend::numeric FROM public.hub_pages h
      WHERE h.linked_cost AND h.spend IS NOT NULL AND h.posted_at>=app.day_start(p_from) AND h.posted_at<app.day_start(p_to)
    ) x GROUP BY x.channel
  ), rewards AS (
    SELECT 'referral'::text AS channel,
           coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS amount
    FROM public.referral_logs rl
    WHERE rl.status <> 'rejected' AND rl.created_at >= app.day_start(p_from) AND rl.created_at < app.day_start(p_to)
  ), chans AS (
    SELECT n.channel FROM news n UNION SELECT e.channel FROM entered e UNION SELECT r.channel FROM rewards r WHERE r.amount > 0
  )
  SELECT c.channel,
         (SELECT count(*) FROM news n WHERE n.channel = c.channel)::integer,
         round(coalesce(e.amount, 0) + coalesce(r.amount, 0), 0), round(coalesce(e.amount, 0), 0), round(coalesce(r.amount, 0), 0),
         coalesce((SELECT array_agg(n.customer_id ORDER BY n.customer_id) FROM news n WHERE n.channel = c.channel), '{}')
  FROM chans c
  LEFT JOIN entered e ON e.channel = c.channel
  LEFT JOIN rewards r ON r.channel = c.channel
$$;

ALTER TABLE public.hub_pages DROP CONSTRAINT previous_version,DROP CONSTRAINT hub_same_store,DROP COLUMN prior_route,DROP COLUMN creative_cost,DROP COLUMN credit_cost;
DROP TABLE public.outreach_hosts;
