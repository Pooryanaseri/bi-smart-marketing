-- =============================================================================
-- 20261005000168_analytics_settings_owner_only
-- The store's analysis settings (customer group boundaries, costs to serve,
-- dead-stock days, tourist months, ...) are the owner's call. The pages only
-- let the owner change them, but the table's policies (0002) let any member
-- write, so a staff member's session could change them (or delete the row)
-- straight through the API. Writes now need the owner's role, as for
-- messaging_settings; reading stays open to every member of the store.
-- Functions that write these settings for the owner (apply_business_profile,
-- decide_calibration, customer_groups) run as app_definer and check the role
-- themselves: unchanged.
-- Down: the 0002 member-wide policies back.
-- =============================================================================

-- +migrate Up

DROP POLICY IF EXISTS analytics_settings_tenant_insert ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_tenant_update ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_tenant_delete ON public.analytics_settings;
CREATE POLICY analytics_settings_owner_insert ON public.analytics_settings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY analytics_settings_owner_update ON public.analytics_settings FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY analytics_settings_owner_delete ON public.analytics_settings FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');

-- +migrate Down

DROP POLICY IF EXISTS analytics_settings_owner_insert ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_owner_update ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_owner_delete ON public.analytics_settings;
CREATE POLICY analytics_settings_tenant_insert ON public.analytics_settings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY analytics_settings_tenant_update ON public.analytics_settings FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY analytics_settings_tenant_delete ON public.analytics_settings FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
