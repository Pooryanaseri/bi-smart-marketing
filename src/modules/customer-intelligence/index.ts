// Customer Intelligence (RFM) — public contract of the module (GR-02).
// Segment rules live in SQL (public.customer_rfm); every row carries evidence.
import type { PoolClient } from 'pg';
import { sourceFrom, type AnalyticsSource } from '../../lib/analytics-source.ts';
import { pgDateToIso } from '../../lib/as-of.ts';

/** Five groups (0166). 'Others', 'Regular', 'Dormant' only in history (campaign assignments before 0166). */
export type Segment = 'VIP' | 'Opportunity' | 'New' | 'At Risk' | 'Churned' | 'Regular' | 'Dormant' | 'Others';

export const SEGMENT_ORDER: Segment[] = ['VIP', 'Opportunity', 'New', 'At Risk', 'Churned'];

export interface RfmRow {
  customerId: string;
  code: string;
  fullName: string | null;
  contactable: boolean;
  /** Anonymised by erase_customer (migration 0014): no name or contact data left. */
  erased: boolean;
  firstPurchaseAt: string;
  lastPurchaseAt: string;
  lifetimeOrders: number;
  recencyDays: number;
  frequency: number;
  monetary: number;
  netProfit: number;
  aov: number | null;
  ipiDays: number | null;
  returnRate: number;
  discountRatio: number;
  expectedNextPurchase: string | null;
  churnProbability: number | null;
  clv: number | null;
  satisfactionScore: number;
  monetaryThreshold: number | null;
  /** PDF §5 scores, 1..5 per seller */
  rScore: number;
  fScore: number;
  mScore: number;
  segment: Segment;
  evidence: {
    segment: { name: Segment; rule: string };
    values: Record<string, number | string | boolean | null>;
    thresholds: Record<string, number | null>;
    notes: string[];
  };
}

const num = (v: unknown) => (v === null || v === undefined ? null : Number(v));

// Latest nightly snapshot on or before asOf; names and consent are always read
// live from customers (an opt-out must never hide behind a snapshot).
const SNAPSHOT_SELECT = `
  SELECT m.*, m.as_of::text AS as_of_text, cu.code AS customer_code,
         nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), '') AS full_name,
         (cu.marketing_consent AND NOT cu.archived_for_marketing) AS marketing_consent,
         (cu.erased_at IS NOT NULL) AS erased
  FROM public.customer_metrics_daily m
  JOIN public.customers cu ON cu.seller_id = m.seller_id AND cu.id = m.customer_id`;
const SNAPSHOT_SQL = `${SNAPSHOT_SELECT}
  WHERE m.as_of = (SELECT max(as_of) FROM public.customer_metrics_daily WHERE as_of <= $1::date AND NOT EXISTS(SELECT FROM app.customer_matches l WHERE l.reviewed_at>=customer_metrics_daily.computed_at))
  ORDER BY m.monetary DESC, cu.code`;

export interface SegmentSummary { segment: Segment; customers: number; monetary: number; netProfit: number; contactable: number }

/**
 * The dashboard's view: per-segment totals, the number of customers and the top 25 by purchase value (one segment or
 * all), from the latest snapshot on or before asOf; live only when no snapshot exists yet. Totals and the list are
 * worked out in SQL: a large store's snapshot (50k customers with their evidence) took 1.7 s to send whole to the app.
 */
export async function getCustomerOverview(db: PoolClient, asOf: string, segment: Segment | null, includeTop = true):
  Promise<{ segments: SegmentSummary[]; total: number; top: RfmRow[]; source: AnalyticsSource }> {
  const { rows: [snap] } = await db.query<{ as_of: string | null }>(
    'SELECT max(as_of)::text AS as_of FROM public.customer_metrics_daily WHERE as_of <= $1::date AND NOT EXISTS(SELECT FROM app.customer_matches l WHERE l.reviewed_at>=customer_metrics_daily.computed_at)', [asOf]);
  if (!snap?.as_of && includeTop) {
    const live = await getCustomerRfm(db, asOf);
    const segments = summarizeSegments(live.rows);
    return { segments, total: live.rows.length, top: (segment ? live.rows.filter((r) => r.segment === segment) : live.rows).slice(0, 25), source: live.source };
  }
  const { rows: agg } = snap?.as_of ? await db.query(`
    SELECT m.segment, count(*)::int AS customers, sum(m.monetary) AS monetary, sum(m.net_profit) AS net_profit,
           count(*) FILTER (WHERE cu.marketing_consent AND NOT cu.archived_for_marketing)::int AS contactable, max(m.computed_at) AS computed_at
    FROM public.customer_metrics_daily m
    JOIN public.customers cu ON cu.seller_id = m.seller_id AND cu.id = m.customer_id
    WHERE m.as_of = $1::date GROUP BY m.segment`, [snap.as_of]) : await db.query(`
    SELECT segment, count(*)::int AS customers, sum(monetary) AS monetary, sum(net_profit) AS net_profit,
      count(*) FILTER (WHERE marketing_consent)::int AS contactable, NULL::timestamptz AS computed_at
    FROM public.customer_rfm_fast($1::date) GROUP BY segment`, [asOf]);
  const top = includeTop && snap?.as_of ? (await db.query(`${SNAPSHOT_SELECT}
    WHERE m.as_of = $1::date AND ($2::text IS NULL OR m.segment = $2)
    ORDER BY m.monetary DESC, cu.code LIMIT 25`, [snap.as_of, segment])).rows : [];
  const by = new Map(agg.map((r) => [r.segment, r]));
  const segments = SEGMENT_ORDER.map((seg) => {
    const r = by.get(seg);
    return { segment: seg, customers: r?.customers ?? 0, monetary: Number(r?.monetary ?? 0), netProfit: Number(r?.net_profit ?? 0), contactable: r?.contactable ?? 0 };
  });
  const computedAt = agg.reduce<Date | null>((a, r) => (a && a > r.computed_at ? a : r.computed_at), null);
  return {
    segments, total: agg.reduce((a, r) => a + r.customers, 0), top: mapRfm(top),
    source: computedAt && snap?.as_of ? { kind: 'snapshot', asOf: snap.as_of, computedAt: new Date(computedAt).toISOString() } : { kind: 'live' },
  };
}

/** Snapshot first; live computation only when no snapshot exists yet. */
export async function getCustomerRfm(db: PoolClient, asOf: string): Promise<{ rows: RfmRow[]; source: AnalyticsSource }> {
  let { rows } = await db.query(SNAPSHOT_SQL, [asOf]);
  if (rows.length === 0) rows = (await db.query('SELECT * FROM public.customer_rfm_fast($1::date)', [asOf])).rows;
  return { rows: mapRfm(rows), source: sourceFrom(rows) };
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
function mapRfm(rows: any[]): RfmRow[] {
  return rows.map((r) => ({
    customerId: r.customer_id,
    code: r.customer_code,
    fullName: r.full_name,
    contactable: r.marketing_consent,
    // the live fallback has no erased_at; erase_customer() sets this code pattern
    erased: r.erased ?? /^erased-[0-9a-f]{12}$/.test(r.customer_code),
    firstPurchaseAt: new Date(r.first_purchase_at).toISOString(),
    lastPurchaseAt: new Date(r.last_purchase_at).toISOString(),
    lifetimeOrders: r.lifetime_orders,
    recencyDays: r.recency_days,
    frequency: r.frequency,
    monetary: Number(r.monetary),
    netProfit: Number(r.net_profit),
    aov: num(r.aov),
    ipiDays: num(r.ipi_days),
    returnRate: Number(r.return_rate),
    discountRatio: Number(r.discount_ratio),
    expectedNextPurchase: pgDateToIso(r.expected_next_purchase),
    churnProbability: num(r.churn_probability),
    clv: num(r.clv),
    satisfactionScore: r.satisfaction_score,
    monetaryThreshold: num(r.monetary_threshold),
    rScore: Number(r.r_score),
    fScore: Number(r.f_score),
    mScore: Number(r.m_score),
    segment: r.segment,
    evidence: r.evidence,
  }));
}

/**
 * Irreversible anonymisation (owner only, reason required — enforced in SQL).
 * Invoices and analytics stay; name, contact data and consent are removed.
 */
export async function eraseCustomer(db: PoolClient, customerId: string, reason: string): Promise<'erased' | 'already_erased'> {
  const { rows } = await db.query('SELECT public.erase_customer($1, $2) AS r', [customerId, reason]);
  return rows[0].r.status;
}

export type ConsentChannel = 'sms' | 'email';

/**
 * Per-channel consent (migration 0022). Withdrawing: any member. Granting: the owner with a
 * written evidence reference. Both rules are enforced in SQL; this only forwards the call.
 */
export async function setChannelConsent(
  db: PoolClient, customerId: string, channel: ConsentChannel, granted: boolean, evidence: string | null,
): Promise<{ consent_sms: boolean; consent_email: boolean }> {
  const { rows } = await db.query('SELECT public.set_channel_consent($1, $2, $3, $4) AS r', [customerId, channel, granted, evidence]);
  return rows[0].r;
}

export const CHANNEL_LABEL: Record<ConsentChannel, string> = { sms: 'پیامک', email: 'ایمیل' };

export const ERASE_NOTICE: Record<string, string> = {
  erased: 'داده‌های شخصی مشتری برای همیشه حذف شد. فاکتورها و آمار بدون نام باقی می‌مانند و پیام‌های در صف لغو شدند.',
  already_erased: 'داده‌های این مشتری قبلاً حذف شده بود.',
};

/** Persian labels + the suggested action from CLAUDE.md §5 (no discounts by default — GR-06). */
export const SEGMENT_META: Record<Segment, { label: string; action: string; tone: string }> = {
  VIP: {
    label: 'مشتری ویژه',
    action: 'نگهداری و تجربه ویژه؛ تخفیف فقط با سود اضافه مثبت.',
    tone: 'primary',
  },
  Opportunity: { label: 'فرصت رشد', action: 'فعال است ولی هنوز پرتکرار و پرخرید نیست: پیشنهاد مرتبط، فروش مکمل و خرید بعدی؛ بدون تخفیف بی‌دلیل.', tone: 'info' },
  New: { label: 'تازه‌وارد', action: 'خوشامد و معرفی دسته‌های محصول.', tone: 'success' },
  'At Risk': {
    label: 'در حال رفتن',
    action: 'کمپین بازگشت با سنجش گروه آزمون/کنترل.',
    tone: 'warning',
  },
  Churned: {
    label: 'رفته',
    action: 'فعال‌سازی مجدد سنجیده؛ تکرار کورکورانه ممنوع.',
    tone: 'danger',
  },
  // history only: groups before 0166 (campaign assignments keep the group they had)
  Regular: {
    label: 'خریدار معمولی (گروه‌بندی قبلی)',
    action: 'اخیراً خریده ولی هنوز پرتکرار یا پرخرید نیست؛ پیشنهاد مرتبط و خرید دوم، بدون تخفیف.',
    tone: 'info',
  },
  Dormant: {
    label: 'دورمانده (گروه‌بندی قبلی)',
    action: 'مدتی است نیامده و در هیچ گروه ارزشمندی نیست؛ هزینه زیاد نکنید: حداکثر یک یادآوری بدون تخفیف.',
    tone: 'muted',
  },
  Others: {
    label: 'سایر (گروه‌بندی قدیمی)',
    action: 'گروه پیش از تغییر گروه‌بندی؛ امروز این مشتری «خریدار معمولی» یا «دورمانده» است.',
    tone: 'info',
  },
};

export function summarizeSegments(rows: RfmRow[]) {
  return SEGMENT_ORDER.map((segment) => {
    const inSeg = rows.filter((r) => r.segment === segment);
    return {
      segment,
      customers: inSeg.length,
      monetary: inSeg.reduce((a, r) => a + r.monetary, 0),
      netProfit: inSeg.reduce((a, r) => a + r.netProfit, 0),
      contactable: inSeg.filter((r) => r.contactable).length,
    };
  });
}

/** Plain-Persian reason for the segment, from the same scores as the SQL rule (GR-09, PDF §5). */
export function explainSegment(
  r: Pick<RfmRow, 'segment' | 'rScore' | 'fScore' | 'mScore' | 'recencyDays' | 'frequency'>,
  fmt: (n: number | null) => string,
): string {
  // 0166: the store's own boundaries decide (its kind of store, then its own sales)
  const rule: Record<Segment, string> = {
    VIP: 'زیاد و سنگین می‌خرد (به اندازه مشتریان پرتکرار صنف شما و در بالای خرید فروشگاه) و هنوز دیر نکرده',
    Opportunity: 'فعال است ولی هنوز پرتکرار و پرخرید نیست؛ جای رشد دارد',
    'At Risk': 'بیشتر از مرز «در خطر» این مشتری گذشته و نیامده',
    Churned: 'بیشتر از مرز «رفته» این مشتری گذشته و نیامده',
    New: 'اولین یا دومین خرید را کرده و هنوز دیر نکرده',
    Regular: 'گروه‌بندی قبلی',
    Dormant: 'گروه‌بندی قبلی',
    Others: 'با هیچ گروهی جور نبود (گروه‌بندی قدیمی)',
  };
  return `${rule[r.segment]} (${fmt(r.recencyDays)} روز از آخرین خرید، ${fmt(r.frequency)} خرید در دوره تحلیل).`;
}

/** Find a customer by name, code or phone (the customers page): at most 25, with their latest segment if any. */
export interface CustomerHit { id: string; code: string; name: string | null; erased: boolean; segment: Segment | null; lastPurchase: string | null }
export async function searchCustomers(db: PoolClient, q: string): Promise<CustomerHit[]> {
  const { rows } = await db.query(`
    SELECT cu.id, cu.code, nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), '') AS name, cu.erased_at IS NOT NULL AS erased,
           m.segment, (SELECT max(i.purchased_at) FROM public.v_valid_invoices i WHERE i.customer_id = cu.id)::text AS last_purchase
    FROM public.customers cu
    LEFT JOIN LATERAL (SELECT x.segment FROM public.customer_metrics_daily x WHERE x.customer_id = cu.id ORDER BY x.as_of DESC LIMIT 1) m ON true
    WHERE cu.code ILIKE '%' || $1 || '%' OR concat_ws(' ', cu.first_name, cu.last_name) ILIKE '%' || $1 || '%'
       OR (app.normalize_phone($1) IS NOT NULL AND cu.phone_norm = app.normalize_phone($1))
    ORDER BY cu.erased_at IS NOT NULL, name NULLS LAST, cu.code LIMIT 25`, [q]);
  return rows.map((r) => ({ id: r.id, code: r.code, name: r.name, erased: r.erased, segment: r.segment, lastPurchase: r.last_purchase }));
}

/** The customer groups' boundaries, in the owner's words (0167): days to «at risk» and «churned», purchases and the top
 *  share by spend for VIP, purchases while «new». */
export interface GroupBounds { atRisk: number; churned: number; fHigh: number; newMax: number; topPct: number }
export interface GroupsPreview { as_of: string | null; saved: boolean; now: Partial<Record<Segment, number>>; new: Partial<Record<Segment, number>>;
  values: { m_high_threshold: number | null } }

/** How many customers each group would get with these boundaries (the latest nightly snapshot); with save (owner only,
 *  the database checks) the boundaries are kept and the groups change at once. Bad values come back as a Persian error. */
export async function customerGroups(db: PoolClient, b: GroupBounds, save: boolean): Promise<GroupsPreview> {
  return (await db.query('SELECT public.customer_groups($1, $2, $3, $4, $5, $6) AS r',
    [b.atRisk, b.churned, b.fHigh, b.newMax, b.topPct, save])).rows[0].r;
}


/**
 * REST API page adapter. Keep the date-scoped SQL function as the source of truth:
 * unlike the dashboard snapshot reader above, this endpoint must never silently
 * substitute an older snapshot for the requested as_of date.
 */
export async function getCustomerRfmPage(
  db: PoolClient, asOf: string, segment: string | null, limit: number, offset: number,
) {
  const { rows } = await db.query(
    `SELECT customer_id, customer_code, recency_days, frequency, monetary, net_profit, aov,
            r_score, f_score, m_score, segment, evidence
       FROM public.customer_rfm_fast($1::date)
      WHERE $2::text IS NULL OR segment = $2
      ORDER BY customer_code LIMIT $3 OFFSET $4`,
    [asOf, segment, limit, offset],
  );
  return rows;
}

/** Read a single customer's metrics for the requested date, including their evidence. */
export async function getCustomerRfmDetail(db: PoolClient, asOf: string, customerId: string) {
  const { rows } = await db.query('SELECT * FROM public.customer_rfm_one($1::date, $2)', [asOf, customerId]);
  return rows[0] ?? null;
}
