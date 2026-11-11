-- =============================================================================
-- 20261005000179_duration_discounts
-- The discount for committing longer: 6 months 5% off, 12 months 10% off the
-- fixed part (3 months stays at list price). Only where the operator has not
-- set a discount yet (still 0); the operator changes it any time in /admin.
-- The success fee is not discounted.
-- Down: back to 0, only where it is still exactly 5 / 10.
-- =============================================================================

-- +migrate Up

UPDATE public.billing_durations SET discount_pct = 5, updated_at = now() WHERE months = 6 AND discount_pct = 0;
UPDATE public.billing_durations SET discount_pct = 10, updated_at = now() WHERE months = 12 AND discount_pct = 0;

-- +migrate Down

UPDATE public.billing_durations SET discount_pct = 0, updated_at = now() WHERE months = 6 AND discount_pct = 5;
UPDATE public.billing_durations SET discount_pct = 0, updated_at = now() WHERE months = 12 AND discount_pct = 10;
