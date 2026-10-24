import type { PoolClient } from 'pg';

/** Competitor tracking (migration 0038, PDF §17). No external access here: rules, gates and the queue live in SQL. */
export const ALERT_FA: Record<string, string> = {
  competitor_lower: 'رقیب ارزان‌تر', significant_change: 'تغییر معنادار قیمت رقیب', stale: 'قیمت قدیمی', none: '—',
};
export const RECOMMENDATION_FA: Record<string, string> = {
  price_review: 'بازبینی قیمت (تصمیم مالک)', bundle: 'باندل به‌جای کاهش قیمت', service_perk: 'مزیت خدماتی (کاهش قیمت زیان‌ده است)',
  no_action: 'بدون اقدام', refresh_price: 'اول قیمت را به‌روز کنید',
};
export const AVAILABILITY_FA: Record<string, string> = { in_stock: 'موجود', out_of_stock: 'ناموجود', unknown: 'نامعلوم' };

export async function getTracked(db: PoolClient) {
  return (await db.query(
    `SELECT t.id, t.product_id, p.sku, p.name AS product_name, t.competitor_name, t.source, t.source_url, t.competitor_product_identifier,
            t.last_price::float8 AS last_price, t.current_price::float8 AS current_price, t.availability, t.checked_at, t.error_count, t.status
       FROM public.competitor_tracking t JOIN public.products p ON p.seller_id = t.seller_id AND p.id = t.product_id
      WHERE t.status <> 'removed' ORDER BY p.sku, t.competitor_name`)).rows;
}
export const getAlerts = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.competitor_alerts($1::date)', [asOf])).rows;
export async function getConnectors(db: PoolClient) {
  return (await db.query(
    `SELECT c.source, c.enabled, c.adapter, c.config, c.refresh_hours, c.config_updated_at, c.legal_attestation, c.legal_attested_at, c.rate_limit_per_minute, c.consecutive_failures,
            c.circuit_open_until, c.last_success_at, c.last_error,
            (SELECT count(*)::int FROM public.competitor_checks k JOIN public.competitor_tracking t ON t.seller_id = k.seller_id AND t.id = k.tracking_id
              WHERE t.source = c.source AND k.status = 'queued') AS queued
       FROM public.competitor_connectors c ORDER BY c.source`)).rows;
}
export const trackProduct = async (db: PoolClient, productId: string, name: string, source: string, url: string | null, identifier: string | null) =>
  (await db.query('SELECT public.track_competitor_product($1, $2, $3, $4, $5) AS r', [productId, name, source, url, identifier])).rows[0].r;
export const recordPrice = async (db: PoolClient, trackingId: string, price: number, availability: string, observedAt: string | null, origin: 'manual' | 'csv', key: string) =>
  (await db.query('SELECT public.record_competitor_price($1, $2, $3, $4, $5, $6) AS r', [trackingId, price, availability, observedAt, origin, key])).rows[0].r;
export const requestCheck = async (db: PoolClient, trackingId: string, key: string) =>
  (await db.query('SELECT public.request_competitor_check($1, $2) AS r', [trackingId, key])).rows[0].r;
export const setConnector = async (db: PoolClient, source: string, enabled: boolean, attestation: string | null, ratePerMinute: number | null) =>
  (await db.query('SELECT public.set_competitor_connector($1, $2, $3, $4) AS r', [source, enabled, attestation, ratePerMinute])).rows[0].r;
export const disableCrawler = async (db: PoolClient) => (await db.query('SELECT public.disable_competitor_crawler() AS r')).rows[0].r;
export const setTrackingStatus = async (db: PoolClient, id: string, status: 'active' | 'paused' | 'removed') =>
  (await db.query('SELECT public.set_competitor_tracking_status($1, $2) AS r', [id, status])).rows[0].r;
export const setConnectorConfig = async (db: PoolClient, source: string, adapter: 'fixture' | 'http_json', config: Record<string, unknown>, refreshHours: number) =>
  (await db.query('SELECT public.set_competitor_connector_config($1, $2, $3::jsonb, $4) AS r', [source, adapter, JSON.stringify(config), refreshHours])).rows[0].r;

/** Owner: a competitor site whose product pages are read automatically (migration 0104). */
export const addCompetitorSite = async (db: PoolClient, name: string, address: string, attestation: string) =>
  (await db.query('SELECT public.add_competitor_site($1, $2, $3) AS r', [name, address, attestation])).rows[0].r as { source: string; host: string };

/** The named site a product link belongs to, if any: its offers are then checked automatically. */
export function siteForUrl(connectors: { source: string; adapter: string; enabled: boolean; config: { host?: string } }[], url: string | null): string | null {
  if (!url) return null;
  let host: string;
  try { const u = new URL(url); if (u.protocol !== 'https:') return null; host = u.hostname.toLowerCase(); } catch { return null; }
  const c = connectors.find((x) => x.adapter === 'web_page' && x.enabled && x.config?.host && (host === x.config.host || host === `www.${x.config.host}`));
  return c?.source ?? null;
}
