import type { TenantClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { parseVoiceSale } from '@/lib/voice-sale.mjs';
import { baleSaleIntent, DRAFT_KEYBOARD, draftText, helpText, NO_KEYBOARD, noMatchText, savedText, todayText } from '@/lib/bale-sale.mjs';
import { listSellProducts, quickSale, quickSaleError } from '@/modules/quick-sale';
import { codeOf, decidedText, decisionIntent, decisionsKeyboard, decisionsText, KINDS } from '@/lib/bale-decisions.mjs';
import { analyticsAsOf } from '@/lib/as-of';
import { getInbox } from '@/modules/today';
import { decideCampaign } from '@/modules/action-engine';
import { decideBundle } from '@/modules/recommender/bundles';

/**
 * «ثبت فروش از بله» (0163): a member's message on the store's bot. The member and the store come from the chat's link
 * (public.bale_member, read by the webhook); the work is done as that member, under RLS, with the claims built here on
 * the server from that row (never from anything in the message). The sale itself is the ordinary quick sale.
 */
export interface BaleMember { seller_id: string; user_id: string; role: 'owner' | 'staff' | 'support'; store: string }
export interface BaleReply { text: string; replyMarkup?: unknown }

const DRAFT_MINUTES = 30;

function claimsOf(m: BaleMember): TenantClaims {
  const now = Math.floor(Date.now() / 1000);
  return { sub: m.user_id, role: 'authenticated', seller_id: m.seller_id, seller_role: m.role, iat: now, exp: now + 300 };
}

interface Draft { items: { product_id: string; name: string; qty: number; price: number }[]; pay: 'cash' | 'pos' | 'bank' | 'credit' | null; phone: string | null; unmatched: string[] }

export async function handleBaleSeller(m: BaleMember, chatId: string, messageId: string, text: string): Promise<BaleReply> {
  const claims = claimsOf(m);
  // «تصمیم در بله»: the owner's own linked chat lists what waits for approval and decides it, as that owner, with the
  // app's own checks (decide_campaign / decide_bundle re-check the role); staff are told it is the owner's
  const d = decisionIntent(text);
  if (d) {
    if (m.role !== 'owner') return { text: 'تأیید کمپین‌ها و بسته‌ها با مالک فروشگاه است.' };
    const waiting = (await withTenant(claims, (db) => getInbox(db, analyticsAsOf(), 'decisions')))
      .filter((i) => i.decidable && KINDS.includes(i.kind));
    if (d.kind === 'list') return { text: decisionsText(waiting, m.store), replyMarkup: waiting.length ? decisionsKeyboard(waiting) : NO_KEYBOARD };
    const item = waiting.find((i) => codeOf(i.id) === d.code);
    if (!item) return { text: 'موردی با این کد منتظر تأیید نیست (شاید قبلاً تصمیم گرفته شده). «تصمیم‌ها» را بفرستید تا فهرست تازه بیاید.', replyMarkup: NO_KEYBOARD };
    const note = d.approve ? 'تأیید از بله' : 'رد از بله';
    await withTenant(claims, (db) => (item.kind === 'campaign'
      ? decideCampaign(db, item.id, d.approve, note)
      : decideBundle(db, item.id, d.approve ? 'approve' : 'reject', note)));
    const rest = waiting.filter((i) => i.id !== item.id);
    return { text: decidedText(item, d.approve) + (rest.length ? `
${rest.length.toLocaleString('fa-IR')} مورد دیگر منتظر است: «تصمیم‌ها».` : ''),
      replyMarkup: rest.length ? decisionsKeyboard(rest) : NO_KEYBOARD };
  }
  const intent = baleSaleIntent(text);
  if (intent === 'help') return { text: helpText(m.store) };
  if (intent === 'today') {
    const d = await withTenant(claims, async (db) => (await db.query(`SELECT count(*)::int AS orders, coalesce(sum(total_amount), 0) AS revenue,
        coalesce(sum(net_profit), 0) AS net_profit FROM public.v_valid_invoices
       WHERE status = 'completed' AND purchased_at >= app.day_start((now() AT TIME ZONE app.business_tz())::date)`)).rows[0]);
    return { text: todayText(d) };
  }
  if (intent === 'cancel') {
    const n = await withTenant(claims, async (db) => (await db.query('DELETE FROM public.bale_sale_drafts WHERE chat_id = $1', [chatId])).rowCount ?? 0);
    return { text: n ? 'پیش‌نویس پاک شد. چیزی ثبت نشد.' : 'پیش‌نویسی منتظر نبود.', replyMarkup: NO_KEYBOARD };
  }
  if (intent === 'confirm') {
    return withTenant(claims, async (db) => {
      const draft = (await db.query<{ message_id: string; payload: Draft }>(
        `DELETE FROM public.bale_sale_drafts WHERE chat_id = $1 RETURNING message_id, payload, created_at > now() - make_interval(mins => $2) AS fresh`,
        [chatId, DRAFT_MINUTES])).rows[0] as ({ message_id: string; payload: Draft; fresh: boolean } | undefined);
      if (!draft || !draft.fresh) return { text: 'پیش‌نویسی منتظر ثبت نیست (پیش‌نویس ۳۰ دقیقه می‌ماند). فروش را دوباره بنویسید.', replyMarkup: NO_KEYBOARD };
      const p = draft.payload;
      try {
        // the same key for the same draft: a repeated «ثبت» (or a retried webhook) never makes a second invoice
        const r = await quickSale(db, {
          idempotency_key: `bale:${chatId}:${draft.message_id}`, phone: p.phone ?? '', name: '', channel: '', pay: p.pay ?? 'cash',
          consent_sms: false, discount_amount: 0, note: 'ثبت از بله',
          items: p.items.map((i) => ({ product_id: i.product_id, quantity: i.qty, unit_price: i.price })),
        });
        return { text: savedText(r), replyMarkup: NO_KEYBOARD };
      } catch (e) {
        throw Object.assign(quickSaleError(e), { replyOnly: true });
      }
    }).catch((e: Error & { replyOnly?: boolean }) => {
      if (e.replyOnly) return { text: `ثبت نشد: ${e.message}`, replyMarkup: NO_KEYBOARD };
      throw e;
    });
  }
  // a sale: read against the store's own products; kept as a draft for «ثبت»
  return withTenant(claims, async (db) => {
    const parsed: Draft = parseVoiceSale(text, await listSellProducts(db));
    if (parsed.items.length === 0) return { text: noMatchText(parsed) };
    await db.query(`INSERT INTO public.bale_sale_drafts (chat_id, seller_id, user_id, message_id, payload) VALUES ($1, $2, $3, $4, $5)
      ON CONFLICT (chat_id) DO UPDATE SET seller_id = EXCLUDED.seller_id, user_id = EXCLUDED.user_id, message_id = EXCLUDED.message_id,
        payload = EXCLUDED.payload, created_at = now()`, [chatId, m.seller_id, m.user_id, messageId, JSON.stringify(parsed)]);
    return { text: draftText(parsed), replyMarkup: DRAFT_KEYBOARD };
  });
}

/** The member's own link to the bot (created on first ask). */
export async function myBaleSaleLink(claims: TenantClaims): Promise<{ code: string; linked: boolean }> {
  return withTenant(claims, async (db) => (await db.query('SELECT public.my_bale_sale_link() AS r')).rows[0].r);
}
