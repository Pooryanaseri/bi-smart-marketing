import { appointments, type Visit } from '../support/appointments.ts';
import { todayContext, messagingAllowed } from './context.ts';
import type { PoolClient } from 'pg';
import { toLatinDigits } from '../../lib/digits.mjs';

/**
 * «پیام شخصی امروز» (migration 0131): regulars who are late, with the reason; a ready personal message from the
 * seller's own phone (no calls), and one tap records it. The rules (who, consent, cool-down) are in SQL. When calling is hard (0155), the
 * same customers get a ready personal message the seller sends from their own phone (SMS or WhatsApp).
 */
export interface CallRow {
  customer_id: string; name: string; code: string; phone: string; days_since: number; usual_days: number;
  year_spend: number; year_profit: number; orders: number; favourite: string | null;
}
export interface CallResults { days: number; calls: number; messages: number; reached: number; contacted: number; buyers: number; revenue: number; net_profit: number }
export const OUTCOMES = ['will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number', 'messaged'] as const;
export type Outcome = (typeof OUTCOMES)[number];

// A due commitment takes precedence over a new marketing contact. Never cache across tenants.
export async function getCallList(db: PoolClient, asOf: string,
  context?: Awaited<ReturnType<typeof todayContext>>, visits?: Visit[]): Promise<CallRow[]> {
  const { limits } = context ?? await todayContext(db, asOf);
  if (!messagingAllowed(limits)) return [];
  return actionable(await contactPool(db, asOf, visits));
}

function actionable<T extends { pending_campaign: boolean }>(rows: T[]) {
  return rows.filter(row => !row.pending_campaign).slice(0, 5);
}

async function contactPool(db: PoolClient, asOf: string, visits?: Visit[]) {
  const { rows } = await db.query<CallRow & { pending_campaign: boolean }>(`
    SELECT f.*, EXISTS (SELECT FROM public.campaign_logs l
      WHERE l.seller_id=app.current_seller_id() AND l.customer_id=f.customer_id AND l.status='queued') AS pending_campaign FROM public.call_list($1::date,20) f
    WHERE NOT EXISTS (SELECT FROM public.v_acquisition_followup a
      WHERE a.customer_id=f.customer_id AND a.pending AND a.due<=$1::date AND a.stage<>'lost')
    ORDER BY f.score DESC,f.customer_id`, [asOf]);
  if (!rows.length) return [];
  const due = new Set((visits ?? await appointments(db, asOf)).filter(v=>v.active && v.late).map(v=>v.customer));
  return rows.filter(r=>!due.has(r.customer_id)).map(r=>({
    ...r, year_spend: Number(r.year_spend), year_profit: Number(r.year_profit) }));
}

interface ContactHistory {
  customer_id: string;
  last_personal_at: Date | null;
  last_sent_at: Date | null;
}

export async function getCalls(db: PoolClient, asOf: string, owner = true) {
  const context = owner ? await todayContext(db,asOf) : undefined;
  const candidates = context ? await contactPool(db, asOf) : [];
  const history = new Map<string, ContactHistory>();
  if (candidates.length) {
    const { rows } = await db.query<ContactHistory>(`
      SELECT c.id AS customer_id,
        (SELECT max(l.called_at) FROM public.call_logs l
         WHERE l.seller_id = c.seller_id AND l.customer_id = c.id) AS last_personal_at,
        (SELECT max(l.sent_at) FROM public.campaign_logs l
         WHERE l.seller_id = c.seller_id AND l.customer_id = c.id AND l.sent_at IS NOT NULL) AS last_sent_at
      FROM public.customers c WHERE c.id = ANY($1::uuid[])`, [candidates.map(c => c.customer_id)]);
    for (const row of rows) history.set(row.customer_id, row);
  }
  const ranked = candidates.map(c => ({ ...c, history: { ...history.get(c.customer_id), pending_campaign: c.pending_campaign } }));
  const list = ranked.slice(0, 5);
  const ready = context && messagingAllowed(context.limits) ? actionable(ranked) : [];
  const results: CallResults = (await db.query('SELECT public.call_results(30) AS r')).rows[0].r;
  return { context, list, ready, results: { ...results, revenue: Number(results.revenue), net_profit: Number(results.net_profit) } };
}

export async function recordCall(db: PoolClient, customerId: string, outcome: Outcome, asOf: string) {
  if (outcome === 'messaged' && !(await db.query(
    'select 1 from public.customers where id=$1 and seller_id=app.current_seller_id() and consent_sms and not archived_for_marketing and erased_at is null', [customerId])).rowCount)
    throw Error('اجازه پیامک معتبر نیست. صفحه را تازه کن.');
  // one record per customer per day: a second tap the same day changes nothing; a message is its own record, so the
  // answer that comes back later the same day («می‌آید») can still be recorded
  await db.query('SELECT public.record_call($1, $2, NULL, $3)', [customerId, outcome, `${outcome === 'messaged' ? 'msg' : 'call'}:${customerId}:${asOf}`]);
}

/** The app's personal message, with its placeholders (the owner can write their own: settings «متن پیام‌ها», 0159). */
export const PERSONAL_DEFAULT = 'سلام {نام} عزیز، از {فروشگاه} پیام می‌دهم. مدتی است خدمت نرسیده‌اید؛ خواستم حالتان را بپرسم. اگر از {کالا} چیزی لازم داشتید، بگویید برایتان کنار می‌گذاریم.';

/**
 * The personal message to send: the owner's text if any, else the app's; short, personal, true facts only, no
 * discount, no deadline (GR-05, GR-06; the owner's text passed the same check). Without a favourite, the app's text
 * drops its last sentence and the owner's says «خرید قبلی‌تان».
 */
export function messageScript(name: string, store: string, favourite: string | null, own: string | null = null): string {
  const first = name.split(' ')[0];
  const base = own ?? (favourite ? PERSONAL_DEFAULT : PERSONAL_DEFAULT.replace(/ اگر از \{کالا\}.*$/, ''));
  return base.replaceAll('{نام}', first).replaceAll('{فروشگاه}', store).replaceAll('{کالا}', favourite ?? 'خرید قبلی‌تان');
}

/** Links that open the seller's own messaging app with the text ready; nothing is sent until they press send. */
export function messageLinks(phone: string, text: string) {
  // the national number (9xxxxxxxxx) from 09…, +98…, 0098… or 98…: SMS dials it as 09…, WhatsApp wants 98…
  const d = toLatinDigits(phone).replace(/\D/g, '');
  const national = d.startsWith('0098') ? d.slice(4) : d.startsWith('98') && d.length === 12 ? d.slice(2) : d.startsWith('0') ? d.slice(1) : d;
  const body = encodeURIComponent(text);
  return { sms: `sms:0${national}?body=${body}`, whatsapp: `https://wa.me/98${national}?text=${body}` };
}
