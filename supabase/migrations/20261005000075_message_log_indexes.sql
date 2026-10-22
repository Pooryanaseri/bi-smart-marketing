-- =============================================================================
-- 20261005000075_message_log_indexes
-- ops_health (every hour, every store) and the owner's status page count the
-- messages sent and failed in the last day / week / five weeks; with no index on
-- those times they read every message log of the store. Measured on a store with
-- 600k message logs: ops_health 440-470 ms -> 165-205 ms. Partial indexes: only
-- rows that were sent / failed. No change of behaviour; RLS untouched (indexes
-- only). An index on invoices (seller_id, created_at) was considered and left
-- out: no query filters invoices on created_at selectively (the snapshot check
-- uses idx_invoices_seller_updated_at from 0074).
-- =============================================================================

-- +migrate Up
CREATE INDEX idx_campaign_logs_seller_sent_at ON public.campaign_logs (seller_id, sent_at) WHERE sent_at IS NOT NULL;
CREATE INDEX idx_campaign_logs_seller_failed_at ON public.campaign_logs (seller_id, failed_at) WHERE failed_at IS NOT NULL;

-- +migrate Down
DROP INDEX IF EXISTS public.idx_campaign_logs_seller_failed_at;
DROP INDEX IF EXISTS public.idx_campaign_logs_seller_sent_at;
