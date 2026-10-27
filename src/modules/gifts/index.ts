import type { PoolClient } from 'pg';

/**
 * «هدیه و استوری» (migration 0130): customers who bring customers. The digital receipt carries a gift for a friend,
 * story links carry the store's own gift, and the report says who came, who bought and what was left after the
 * gift. Every rule (the profit gate, one gift per person, consent) is in SQL; this module reads and forwards.
 */
export interface Gate { ok: boolean; amount: number; avg_profit: number | null; orders: number; basis: 'first_orders' | 'all_orders' | 'none'; reason: string | null }
export interface LinkRow {
  id: string; code: string; title: string; channel: string; amount: number; days: number; active: boolean; created_at: string; gate: Gate | null;
  claims: number; buyers: number; orders: number; revenue: number; net_profit: number; gift_used: number;
}
export interface FriendsRow { claims: number; buyers: number; orders: number; revenue: number; net_profit: number; gift_used: number; sharers: number; receipts_sent: number }
export interface GiftsView {
  receiptEnabled: boolean; messagingEnabled: boolean;
  program: { enabled: boolean; referee_reward: number; referee_reward_days: number; referrer_reward: number; min_referrer_orders: number; min_order_amount: number };
  friendGate: Gate; storyGate: Gate; suggested: number;
  links: LinkRow[]; friends: FriendsRow; days: number;
}

const n = (v: unknown) => Number(v) || 0;

export async function getGifts(db: PoolClient, days = 90): Promise<GiftsView> {
  const s = (await db.query('SELECT receipt_enabled, messaging_enabled FROM public.messaging_settings LIMIT 1')).rows[0];
  const p = (await db.query(`SELECT enabled, referee_reward::float8 AS referee_reward, referee_reward_days, referrer_reward::float8 AS referrer_reward,
      min_referrer_orders, min_order_amount::float8 AS min_order_amount FROM public.referral_programs LIMIT 1`)).rows[0]
    ?? { enabled: true, referee_reward: 50000, referee_reward_days: 30, referrer_reward: 100000, min_referrer_orders: 2, min_order_amount: 500000 };
  const seller = (await db.query('SELECT id FROM public.sellers LIMIT 1')).rows[0]?.id;
  const gate = async (amount: number): Promise<Gate> => (await db.query('SELECT app.gift_gate($1, $2) AS g', [seller, amount])).rows[0].g;
  const friendGate = await gate(n(p.referee_reward));
  // a suggestion for a story gift: the referral gift, or a third of the average first order's profit if that is lower
  const avg = n(friendGate.avg_profit);
  const suggested = avg > 0 ? Math.max(10000, Math.min(n(p.referee_reward) || 50000, Math.floor(avg / 3 / 10000) * 10000)) : n(p.referee_reward) || 50000;
  const r = (await db.query('SELECT public.gift_report($1) AS r', [days])).rows[0].r;
  return {
    receiptEnabled: Boolean(s?.receipt_enabled), messagingEnabled: Boolean(s?.messaging_enabled),
    program: { enabled: p.enabled, referee_reward: n(p.referee_reward), referee_reward_days: p.referee_reward_days, referrer_reward: n(p.referrer_reward),
      min_referrer_orders: p.min_referrer_orders, min_order_amount: n(p.min_order_amount) },
    friendGate, storyGate: await gate(suggested), suggested,
    links: (r.links as LinkRow[]).map((l) => ({ ...l, amount: n(l.amount), revenue: n(l.revenue), net_profit: n(l.net_profit), gift_used: n(l.gift_used) })),
    friends: { ...r.friends, revenue: n(r.friends.revenue), net_profit: n(r.friends.net_profit), gift_used: n(r.friends.gift_used) },
    days,
  };
}

/** Owner: the digital receipt on or off (the column grant and the owner policy decide who may). */
export async function setReceiptEnabled(db: PoolClient, on: boolean) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET receipt_enabled = $1', [on]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

export async function createStoryLink(db: PoolClient, title: string, amount: number, days: number, channel: string): Promise<{ created: boolean; code?: string; gate: Gate }> {
  return (await db.query('SELECT public.create_story_link($1, $2, $3, $4) AS r', [title, amount, days, channel])).rows[0].r;
}

export async function setGiftLinkActive(db: PoolClient, id: string, active: boolean) {
  await db.query('SELECT public.set_gift_link_active($1, $2)', [id, active]);
}

/** The text for a story or a post: only true facts (the gift, how to get it, how long it lasts); no deadline (GR-05). */
export function storyText(store: string, amount: string, days: number, url: string): string {
  return `🎁 ${amount} هدیه برای اولین خرید از ${store}\nپیوند را بزنید و شماره همراهتان را ثبت کنید؛ هدیه به کیف پولتان اضافه می‌شود و تا ${days.toLocaleString('fa-IR')} روز در خرید اول از مبلغ کم می‌شود.\n${url}`;
}

/** One line per link, in words: who came, who bought, and what was left after the gift. */
export function linkVerdict(l: { claims: number; buyers: number; net_profit: number; gift_used: number }, money: (v: number) => string): string {
  if (l.claims === 0) return 'هنوز کسی با این پیوند هدیه نگرفته است.';
  const who = `${l.claims.toLocaleString('fa-IR')} نفر هدیه گرفتند و ${l.buyers.toLocaleString('fa-IR')} نفرشان خرید کردند`;
  if (l.buyers === 0) return `${who}. ${l.claims >= 10 ? 'هنوز خریدی نشده؛ متن یا مبلغ هدیه را عوض کنید.' : 'هنوز زود است؛ معمولاً خرید چند روز بعد می‌آید.'}`;
  return `${who}؛ سود خالص خریدهایشان ${money(l.net_profit)} بود (هدیه مصرف‌شده، ${money(l.gift_used)}، از آن کم شده است).`;
}

/** «همکار فروش» (migration 0134): partners' links, what their customers left and what the partner is owed. */
export interface PartnerRow {
  id: string; code: string; name: string; phone: string | null; pct: number; commission_days: number; amount: number; days: number; active: boolean;
  created_at: string; people: number; buyers: number; revenue: number; net_profit: number; commission: number; paid: number;
}
export async function getPartners(db: PoolClient): Promise<PartnerRow[]> {
  const rows = (await db.query('SELECT public.partner_report() AS r')).rows[0].r as PartnerRow[];
  return rows.map((p) => ({ ...p, pct: n(p.pct), amount: n(p.amount), revenue: n(p.revenue), net_profit: n(p.net_profit), commission: n(p.commission), paid: n(p.paid) }));
}
export async function createPartnerLink(db: PoolClient, name: string, phone: string | null, pct: number, amount: number, days: number, commissionDays: number):
    Promise<{ created: boolean; code?: string; gate: Gate }> {
  return (await db.query('SELECT public.create_partner_link($1, $2, $3, $4, $5, $6) AS r', [name, phone, pct, amount, days, commissionDays])).rows[0].r;
}
export async function recordPartnerPayout(db: PoolClient, linkId: string, amount: number, note: string | null, key: string) {
  await db.query('SELECT public.record_partner_payout($1, $2, $3, $4)', [linkId, amount, note, key]);
}
/** What the partner posts: the gift is real and gated; no deadline (GR-05). */
export function partnerText(store: string, amount: string, days: number, url: string): string {
  return `با این پیوند ${amount} هدیه برای اولین خرید از ${store} می‌گیرید (تا ${days.toLocaleString('fa-IR')} روز):\n${url}`;
}
