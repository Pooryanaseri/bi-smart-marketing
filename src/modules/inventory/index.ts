// Inventory Intelligence — public contract of the module (GR-02).
// The rules themselves live in SQL (public.inventory_intelligence); this module
// only reads them through a tenant-scoped connection and adds presentation.
import type { PoolClient } from 'pg';
import { sourceFrom, type AnalyticsSource } from '../../lib/analytics-source.ts';

export type InventorySignal = 'restock' | 'dead_stock' | 'low_velocity' | 'healthy';
export type Trend = 'up' | 'flat' | 'down';

export interface InventoryRow {
  productId: string;
  sku: string;
  name: string;
  onHand: number;
  unitsSoldWindow: number;
  windowDays: number;
  velocity: number;
  daysOfCover: number | null;
  lastSaleAt: string | null;
  daysNoSale: number | null;
  trend: Trend;
  velocityThreshold: number | null;
  isDeadStock: boolean;
  needsRestock: boolean;
  isLowVelocity: boolean;
  signal: InventorySignal;
  evidence: InventoryEvidence;
}

export interface InventoryEvidence {
  as_of: string;
  window: { days: number; from: string; to: string };
  values: Record<string, number | string | null>;
  thresholds: {
    dead_stock_days: number;
    restock_cover_days: number;
    low_velocity_percentile: number;
    low_velocity_cutoff: number | null;
    reorder_point?: number | null;
  };
  rules: { rule: string; fired: boolean; condition: string }[];
}

const num = (v: unknown) => (v === null || v === undefined ? null : Number(v));

const SNAPSHOT_SQL = `
  SELECT m.*, m.as_of::text AS as_of_text, p.sku, p.name AS product_name
  FROM public.inventory_metrics_daily m
  JOIN public.products p ON p.seller_id = m.seller_id AND p.id = m.product_id
  WHERE m.as_of = (SELECT max(as_of) FROM public.inventory_metrics_daily WHERE as_of <= $1::date)
  ORDER BY p.sku`;

/** Snapshot first; live computation only when no snapshot exists yet. */
export async function getInventoryIntelligence(db: PoolClient, asOf: string): Promise<{ rows: InventoryRow[]; source: AnalyticsSource }> {
  let { rows } = await db.query(SNAPSHOT_SQL, [asOf]);
  if (rows.length === 0) rows = (await db.query('SELECT * FROM public.inventory_intelligence($1::date)', [asOf])).rows;
  return { rows: mapInventory(rows), source: sourceFrom(rows) };
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
function mapInventory(rows: any[]): InventoryRow[] {
  return rows.map((r) => ({
    productId: r.product_id,
    sku: r.sku,
    name: r.product_name,
    onHand: r.on_hand,
    unitsSoldWindow: r.units_sold_window,
    windowDays: r.window_days,
    velocity: Number(r.velocity),
    daysOfCover: num(r.days_of_cover),
    lastSaleAt: r.last_sale_at ? new Date(r.last_sale_at).toISOString() : null,
    daysNoSale: r.days_no_sale,
    trend: r.trend,
    velocityThreshold: num(r.velocity_threshold),
    isDeadStock: r.is_dead_stock,
    needsRestock: r.needs_restock,
    isLowVelocity: r.is_low_velocity,
    signal: r.primary_signal,
    evidence: r.evidence,
  }));
}

export const SIGNAL_META: Record<InventorySignal, { label: string; tone: 'danger' | 'warning' | 'info' | 'success'; action: string }> = {
  restock: {
    label: 'نیاز به تأمین',
    tone: 'danger',
    action: 'موجودی کمتر از مرز پوشش است و تقاضا رو به افزایش یا ثابت است؛ سفارش تأمین را بررسی کنید.',
  },
  dead_stock: {
    label: 'موجودی راکد',
    tone: 'warning',
    action: 'کالا مدتی فروش نداشته است. کمپین تخلیه فقط در صورتی که سود اضافه مثبت باشد.',
  },
  low_velocity: {
    label: 'گردش کند',
    tone: 'info',
    action: 'سرعت فروش زیر صدک فروشگاه است؛ قیمت، نمایش یا جایگاه کالا را بازبینی کنید.',
  },
  healthy: { label: 'سالم', tone: 'success', action: 'اقدامی لازم نیست.' },
};

export const TREND_LABEL: Record<Trend, string> = { up: 'صعودی', flat: 'ثابت', down: 'نزولی' };

const sumKnown = (vals: unknown[]): number | null =>
  vals.some((v) => v === undefined || v === null) ? null : vals.reduce<number>((a, v) => a + Number(v), 0);

export function summarizeInventory(rows: InventoryRow[]) {
  return {
    total: rows.length,
    restock: rows.filter((r) => r.needsRestock).length,
    deadStock: rows.filter((r) => r.isDeadStock).length,
    lowVelocity: rows.filter((r) => r.isLowVelocity).length,
    deadStockUnits: rows.filter((r) => r.isDeadStock).reduce((a, r) => a + r.onHand, 0),
    // PDF §6: value of stock (on hand x cost); a row without stock_value (older snapshots) makes the
    // total unknown (null, shown as —), never a fake 0
    deadStockValue: sumKnown(rows.filter((r) => r.isDeadStock).map((r) => r.evidence.values.stock_value)),
    stockValue: sumKnown(rows.map((r) => r.evidence.values.stock_value)),
  };
}

/** Plain-Persian evidence lines for one product (GR-09). */
export function explainInventory(r: InventoryRow, fmt: (n: number | null) => string): string[] {
  const t = r.evidence.thresholds;
  const lines = [
    `فروش ${fmt(r.unitsSoldWindow)} واحد در ${fmt(r.windowDays)} روز گذشته ← سرعت ${fmt(r.velocity)} واحد در روز.`,
    r.daysOfCover === null
      ? 'بدون فروش در بازه؛ روزهای پوشش تعریف‌نشده است.'
      : `موجودی ${fmt(r.onHand)} ÷ سرعت ${fmt(r.velocity)} = ${fmt(r.daysOfCover)} روز پوشش (مرز تأمین: ${fmt(t.restock_cover_days)} روز).`,
    `فروش نیمه دوم بازه ${fmt(Number(r.evidence.values.units_recent_half))} در برابر نیمه اول ${fmt(Number(r.evidence.values.units_earlier_half))} ← روند ${TREND_LABEL[r.trend]}.`,
    `${fmt(r.daysNoSale)} روز از آخرین فروش (مرز راکد: ${fmt(t.dead_stock_days)} روز).`,
  ];
  if (t.reorder_point !== undefined && t.reorder_point !== null) {
    lines.push(`نقطه سفارش ${fmt(t.reorder_point)} واحد؛ موجودی ${fmt(r.onHand)} ${r.onHand <= t.reorder_point ? '← به نقطه سفارش رسیده است' : 'بالاتر از آن است'}.`);
  }
  if (r.evidence.values.stock_value !== undefined && r.evidence.values.stock_value !== null) {
    lines.push(`ارزش موجودی (موجودی × بها): ${fmt(Number(r.evidence.values.stock_value))} تومان.`);
  }
  if (t.low_velocity_cutoff !== null) {
    lines.push(`مرز گردش کند (صدک ${fmt(t.low_velocity_percentile * 100)}): ${fmt(t.low_velocity_cutoff)} واحد در روز.`);
  }
  return lines;
}


/**
 * Date-exact REST adapter. The dashboard reader may use the latest snapshot on
 * or before asOf; API routes historically call inventory_intelligence(asOf)
 * directly. Keep that exact-date behavior and each route's original projection,
 * filtering and ordering here so the module migration does not change the API.
 */
export type InventoryApiView = 'all' | 'dead-stock' | 'restock-alerts' | 'velocity';

const INVENTORY_API_QUERIES: Record<InventoryApiView, string> = {
  all: 'SELECT * FROM public.inventory_intelligence($1::date) ORDER BY sku',
  'dead-stock': `SELECT product_id, sku, product_name, on_hand, units_sold_window, window_days, velocity, days_of_cover, days_no_sale,
                        dead_ratio, trend, is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence
                   FROM public.inventory_intelligence($1::date) WHERE is_dead_stock ORDER BY sku`,
  'restock-alerts': `SELECT product_id, sku, product_name, on_hand, units_sold_window, window_days, velocity, days_of_cover, days_no_sale,
                            dead_ratio, trend, is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence
                       FROM public.inventory_intelligence($1::date) WHERE needs_restock ORDER BY sku`,
  velocity: `SELECT product_id, sku, product_name, on_hand, units_sold_window, window_days, velocity, days_of_cover, days_no_sale,
                    dead_ratio, trend, is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence
               FROM public.inventory_intelligence($1::date) WHERE true ORDER BY velocity DESC NULLS LAST, sku`,
};

/** Execute the unchanged SQL source with the exact date and route-specific API shape. */
export async function getInventoryApiRows(db: PoolClient, asOf: string, view: InventoryApiView) {
  const { rows } = await db.query(INVENTORY_API_QUERIES[view], [asOf]);
  return rows;
}
