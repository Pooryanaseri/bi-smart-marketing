// Inquiries (migration 0087): people who asked about a product and did not buy. Recording, the owner's consent step
// and the follow-up rules live in SQL (record_inquiry, confirm_inquiry_consent, update_inquiry, generate_suggestions).
import type { PoolClient } from 'pg';

export const CHANNELS = ['in_store', 'instagram_dm', 'phone', 'website', 'other'] as const;
export const ASKED = ['availability', 'price', 'size', 'shipping', 'other'] as const;
export const OUTCOMES = ['thinking', 'bought', 'too_expensive', 'out_of_stock', 'other'] as const;
export type InquiryChannel = (typeof CHANNELS)[number];
export type Outcome = (typeof OUTCOMES)[number];

export const CHANNEL_FA: Record<InquiryChannel, string> = {
  in_store: 'حضوری', instagram_dm: 'دایرکت اینستاگرام', phone: 'تلفن', website: 'سایت', other: 'سایر',
};
export const ASKED_FA: Record<(typeof ASKED)[number], string> = {
  availability: 'موجودی', price: 'قیمت', size: 'سایز', shipping: 'ارسال', other: 'سایر',
};
export const OUTCOME_FA: Record<Outcome, string> = {
  thinking: 'فکر می‌کند', bought: 'خرید کرد', too_expensive: 'گران بود', out_of_stock: 'ناموجود بود', other: 'سایر',
};
export const STATUS_FA: Record<string, string> = { open: 'باز', converted: 'خریدار شد', closed: 'بسته' };

export const isIn = <T extends string>(list: readonly T[], v: string): v is T => (list as readonly string[]).includes(v);

/** "SKU — name" for the product field's suggestions; the SKU before the dash identifies the product. */
export async function productChoices(db: PoolClient): Promise<string[]> {
  const { rows } = await db.query('SELECT sku, name FROM public.products WHERE is_active ORDER BY name LIMIT 2000');
  return rows.map((r) => `${r.sku} — ${r.name}`);
}

export async function productIdBySku(db: PoolClient, sku: string): Promise<string | null> {
  const { rows } = await db.query('SELECT id FROM public.products WHERE sku = app.normalize_sku($1)', [sku]);
  return rows[0]?.id ?? null;
}

export interface RecordInput {
  channel: InquiryChannel; product_id: string | null; product_text: string | null; asked: string; quoted_price: string | null;
  outcome: Outcome; note: string | null; phone: string | null; name: string | null; handle: string | null; sms_permission: boolean;
}

export async function recordInquiry(db: PoolClient, v: RecordInput) {
  const { rows } = await db.query('SELECT public.record_inquiry($1::jsonb) AS r', [JSON.stringify(v)]);
  return rows[0].r as { inquiry_id: string; customer_id: string | null; customer_created: boolean; consent: string; in_stock: boolean | null };
}

export const confirmConsent = (db: PoolClient, id: string, confirm: boolean) =>
  db.query('SELECT public.confirm_inquiry_consent($1, $2)', [id, confirm]);

export const updateInquiry = (db: PoolClient, id: string, outcome: Outcome | null, followedUp: boolean) =>
  db.query('SELECT public.update_inquiry($1, $2, $3)', [id, outcome, followedUp]);

export interface InquiryRow {
  id: string; created_at: string; channel: InquiryChannel; product: string; asked: string; outcome: Outcome; status: string;
  quoted_price: number | null; in_stock: boolean | null; contact_handle: string | null; note: string | null; consent_request: string;
  responsible_id?:string;requested_on?:string; intake?:Record<string,string>; due_now?: boolean; followed_up_at: string | null; customer_id: string | null; customer_name: string | null; phone: string | null; consent_sms: boolean | null;
}

const ROW_SQL = `SELECT (to_jsonb(i)->>'responsible_id')::uuid responsible_id, (c.erased_at is null and not coalesce(c.archived_for_marketing,false)) permitted_contact, to_jsonb(i)->'intake' intake,to_jsonb(i)->>'requested_on' requested_on,case when (to_jsonb(i)->>'requested_on') is not null then i.followed_up_at is null and (to_jsonb(i)->>'requested_on')::date <= (now() at time zone app.business_tz())::date when i.customer_id is null then i.followed_up_at is null else coalesce(f.pending and f.due <= (now() at time zone app.business_tz())::date,false) end due_now, i.id, i.created_at, i.channel, coalesce(p.name, i.product_text) AS product, i.asked, i.outcome, i.status,
    i.quoted_price::float8 AS quoted_price, i.in_stock, i.contact_handle, i.note, i.consent_request, i.followed_up_at, i.customer_id,
    coalesce(nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''),to_jsonb(i)->>'contact_label') AS customer_name, c.phone, c.consent_sms
  FROM public.inquiries i
  LEFT JOIN public.v_acquisition_followup f ON f.id=i.id
  LEFT JOIN public.products p ON p.id = i.product_id
  LEFT JOIN public.customers c ON c.id = i.customer_id`;

/** Recent inquiries; the page splits them into the owner's consent requests, manual follow-ups and the rest. */
export async function recentInquiries(db: PoolClient, limit = 200): Promise<InquiryRow[]> {
  return (await db.query(`${ROW_SQL} ORDER BY ((to_jsonb(i)->>'requested_on') is not null and i.status='open' and i.followed_up_at is null and (to_jsonb(i)->>'requested_on')::date <= (now() at time zone app.business_tz())::date) DESC,i.created_at DESC LIMIT $1`, [limit])).rows;
}

/**
 * Who needs a person, not an SMS: open, asked in the last 14 days, not followed up, no automatic message possible
 * (no mobile or no SMS consent), and not already bought.
 */
export const needsManualFollowUp = (r: InquiryRow, now = Date.now()) =>
  !!(r.requested_on||r.contact_handle||r.phone) && r.status === 'open' && r.outcome !== 'bought' && (r.due_now ?? !r.followed_up_at) && (!!r.requested_on || !!r.responsible_id || (!(r.customer_id && r.consent_sms) && now - Date.parse(r.created_at) < 14 * 86_400_000));

export async function followUpTeam(db:PoolClient){
  if(!(await db.query("select to_regprocedure('app.inquiry_team()') ok")).rows[0].ok)return [];
  return (await db.query<{person:string;position_key:string;label:string}>('select * from app.inquiry_team() order by position_key,label')).rows;
}
export async function inquiryPage(db:PoolClient,kind:'manual'|'consent'|'history',page=1,mine=false,onlyCount=false){
  const where=kind==='history'?'true':kind==='consent'?"consent_request='pending'":`
    status='open' AND outcome<>'bought' AND due_now AND
    (requested_on IS NOT NULL OR (permitted_contact AND (nullif(phone,'') IS NOT NULL OR nullif(contact_handle,'') IS NOT NULL)
       AND (responsible_id IS NOT NULL OR (created_at>now()-interval '14 days' AND NOT coalesce(consent_sms,false)))))`;
  const filter=mine?'AND responsible_id=app.current_user_id()':'';
  const base=`FROM (${ROW_SQL} WHERE i.seller_id=app.current_seller_id()) q WHERE ${where} ${filter}`;
  const total=(await db.query('select count(*)::int n '+base)).rows[0].n as number;
  const pages=Math.max(1,Math.ceil(total/50));
  const current=Math.min(pages,Math.max(1,Number.isSafeInteger(page)?page:1));
  const order=kind==='manual'?'(responsible_id=app.current_user_id()) desc nulls last,coalesce(requested_on::date,(created_at at time zone app.business_tz())::date),created_at':'created_at desc';
  const rows=onlyCount?[]:(await db.query<InquiryRow>(`select * ${base} order by ${order},id limit 50 offset $1`,[(current-1)*50])).rows;
  return {rows,total,pages,current};
}

export interface Report {
  mature:number;eligible:number;buyers:number;orders:number;same_item:number;alternative:number;late:number;declared:number;
  inquiries: number; converted: number; with_contact: number; open: number;
  by: { dimension: 'channel' | 'outcome'; key: string; inquiries: number; converted: number; rate: number; lo: number; hi: number }[];
  products: { product: string; product_id: string | null; asked: number; out_of_stock: number; too_expensive: number; converted: number;
    avg_quoted: number | null; price_now: number | null }[];
}

export async function getReport(db: PoolClient, asOf: string, days: number): Promise<Report> {
  return (await db.query('SELECT public.inquiry_report($1::date, $2) AS r', [asOf, days])).rows[0].r;
}

/** The owner's discount offer to inquiries still not bought after N days (migration 0088). */
export interface OfferSettings { enabled: boolean; afterDays: number; discountPct: number | null; maxDiscountPct: number }

export async function getOfferSettings(db: PoolClient): Promise<OfferSettings | null> {
  const { rows } = await db.query(`SELECT inquiry_offer_enabled AS enabled, inquiry_offer_after_days AS "afterDays",
      inquiry_offer_discount_pct::float8 AS "discountPct", max_discount_pct::float8 AS "maxDiscountPct" FROM public.messaging_settings`);
  return rows[0] ?? null;
}

/** Owner only (RLS); the bounds are the table's CHECKs. */
export async function setOfferSettings(db: PoolClient, v: { enabled: boolean; afterDays: number; discountPct: number | null }) {
  const { rowCount } = await db.query(
    'UPDATE public.messaging_settings SET inquiry_offer_enabled = $1, inquiry_offer_after_days = $2, inquiry_offer_discount_pct = $3',
    [v.enabled, v.afterDays, v.discountPct]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}
