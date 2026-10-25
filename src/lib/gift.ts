import 'server-only';
import { withPublicActions } from './db';
import { codeHmac, emailKey, giftSms, ipKey, newCode, sendServiceSms } from './local-auth.mjs';

/**
 * The public gift claim (migration 0130), like the local login: every call runs as app_public_actions, and the
 * number and the code reach the database only as HMACs keyed by JWT_SECRET (the number itself only in the claim,
 * where it becomes the customer's).
 */
export const GIFT_LINK = /^[0-9A-Za-z]{10}$/;
/** The number between the two steps (15 minutes), per link; never shown to anyone but the visitor. */
export const GIFT_COOKIE = 'bi_gift';
const phoneKey = (phone: string) => emailKey(`gift-phone:${phone}`);
const giftHmac = (link: string, phone: string, code: string) => codeHmac(`gift:${link}:${phone}`, code);

export interface GiftPage {
  store: string; kind: 'friend' | 'story'; title: string | null; open: boolean; reason: 'closed' | 'paused' | null;
  amount?: number; days?: number;
}

export async function giftPage(link: string): Promise<GiftPage | null> {
  if (!GIFT_LINK.test(link)) return null;
  return withPublicActions(async (db) => (await db.query('SELECT public.gift_page($1) AS p', [link])).rows[0].p);
}

/** Step 1: a 6-digit code to the number. 'closed' when the link gives nothing now. */
export async function requestGiftCode(link: string, phone: string, store: string, ip: string | null): Promise<'sent' | 'rate' | 'closed' | 'unavailable'> {
  const code = newCode();
  const s: string = await withPublicActions(async (db) => (await db.query(
    'SELECT public.gift_request_code($1, $2, $3, $4) AS s', [link, phoneKey(phone), giftHmac(link, phone, code), ipKey(ip)])).rows[0].s);
  if (s !== 'send') return s === 'rate' ? 'rate' : 'closed';
  const r = await sendServiceSms(phone, giftSms(code, store), 'gift');
  if (!r.ok) console.error(`gift code failed: ${r.error}`);
  return r.ok ? 'sent' : 'unavailable';
}

export interface GiftClaim { status: string; store?: string; amount?: number; days?: number; consent?: boolean; consent_pending?: boolean }

/** Step 2: the code, a name and the customer's own choice about messages -> the gift (or why not). */
export async function claimGift(link: string, phone: string, code: string, name: string | null, consent: boolean): Promise<GiftClaim> {
  return withPublicActions(async (db) => (await db.query('SELECT public.claim_gift($1, $2, $3, $4, $5, $6) AS r',
    [link, phone, phoneKey(phone), giftHmac(link, phone, code), name, consent])).rows[0].r);
}
