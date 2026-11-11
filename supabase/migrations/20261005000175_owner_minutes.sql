-- =============================================================================
-- 20261005000175_owner_minutes
-- How many minutes a day the owner has for the profit goal's tools: the goal
-- page then marks the steps that fit in them, ranked by profit per minute of
-- the owner's time (lib/goal.mjs), so a busy owner does the most profitable
-- minutes first. NULL = not said (no line drawn). Written by the owner only
-- (analytics_settings' policies, 0168).
-- Down: the column dropped (guarded while an owner has set it, unless
--   --allow-data-loss).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.analytics_settings
  ADD COLUMN owner_minutes_per_day smallint CONSTRAINT analytics_settings_owner_minutes_check CHECK (owner_minutes_per_day BETWEEN 5 AND 240);
GRANT INSERT (owner_minutes_per_day), UPDATE (owner_minutes_per_day) ON public.analytics_settings TO authenticated;
COMMENT ON COLUMN public.analytics_settings.owner_minutes_per_day IS 'minutes a day the owner has for the profit goal''s tools (0175); NULL = not said';

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.analytics_settings WHERE owner_minutes_per_day IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'owners set their daily minutes; revert with --allow-data-loss to drop them';
  END IF;
END $$;
REVOKE INSERT (owner_minutes_per_day), UPDATE (owner_minutes_per_day) ON public.analytics_settings FROM authenticated;
ALTER TABLE public.analytics_settings DROP COLUMN IF EXISTS owner_minutes_per_day;
