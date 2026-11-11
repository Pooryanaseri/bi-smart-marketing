-- =============================================================================
-- 20261005000185_two_tiers
-- Two tiers instead of three: «همراه» and «ویژه» are one (the same supporter,
-- the same rights since 0184), and the prices follow:
-- - «پایه» (base, monitor): 5,000,000 toman a month = 15,000,000 for 3 months
--   (the floor), unchanged;
-- - «همراه» (support, standard): 10,000,000 a month = 30,000,000 for 3 months
--   (it now carries the old «ویژه»'s weekly work too); the success fee terms
--   left as they were (off since 0180).
-- - «ویژه» (premium) removed when nothing uses it; otherwise only taken off sale
--   (a store already on it keeps its paid time).
-- Prices stay the operator's to change in /admin (operator_set_plan, audited;
-- never under the floor); the store size and duration discounts apply on top.
-- Down: «ویژه» back (off sale) and «همراه» back to 8,000,000 where unchanged.
-- =============================================================================

-- +migrate Up

UPDATE public.billing_plans SET monthly_toman = 10000000 WHERE key = 'support' AND monthly_toman = 8000000;
DELETE FROM public.billing_plans p WHERE p.key = 'premium'
  AND NOT EXISTS (SELECT 1 FROM public.billing_payments x WHERE x.plan_key = p.key)
  AND NOT EXISTS (SELECT 1 FROM public.subscriptions x WHERE x.plan_key = p.key)
  AND NOT EXISTS (SELECT 1 FROM public.success_fees x WHERE x.plan_key = p.key);
UPDATE public.billing_plans SET active = false WHERE key = 'premium';

-- +migrate Down

INSERT INTO public.billing_plans (key, name_fa, monthly_toman, active, support, success_rate_pct, success_cap_multiple, floor_monthly_toman)
VALUES ('premium', 'ویژه', 13000000, false, 'dedicated', NULL, 2, 5000000)
ON CONFLICT (key) DO NOTHING;
UPDATE public.billing_plans SET monthly_toman = 8000000 WHERE key = 'support' AND monthly_toman = 10000000;
