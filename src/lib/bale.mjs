// Bale messenger (migration 0101): the bot's updates, its sendMessage, and a customer's invite link.
// Bale's bot API follows Telegram's: https://tapi.bale.ai/bot<token>/<method>. Env: BALE_ENABLED (kill switch),
// BALE_BOT_TOKEN, BALE_BOT_USERNAME, BALE_WEBHOOK_SECRET (the webhook path, >= 32 chars). Secrets stay in env.

const CODE = /^[0-9A-Za-z]{10}$/;
const STOP = /^\s*(\/stop|لغو(?:[0-9۰-۹]*)|stop)\s*$/i;

/**
 * What a bot update asks: link (/start <code>), stop («لغو», /stop), any other text (0163: a member may be writing a
 * sale; the webhook decides by the chat), or nothing we act on.
 * @returns {{ kind: 'start', chatId: string, code: string } | { kind: 'stop', chatId: string } | { kind: 'text', chatId: string, text: string, messageId: string } | { kind: 'ignore', chatId: string | null }}
 */
export function parseBaleUpdate(update) {
  const msg = update?.message;
  const chatId = msg?.chat?.id;
  const id = typeof chatId === 'number' || (typeof chatId === 'string' && /^-?\d{1,20}$/.test(chatId)) ? String(chatId) : null;
  const text = typeof msg?.text === 'string' ? msg.text.trim() : '';
  if (!id) return { kind: 'ignore', chatId: null };
  const start = text.match(/^\/start(?:@\w+)?\s+(\S+)$/);
  if (start && CODE.test(start[1])) return { kind: 'start', chatId: id, code: start[1] };
  if (STOP.test(text)) return { kind: 'stop', chatId: id };
  const mid = msg?.message_id;
  if (text && text.length <= 500 && (typeof mid === 'number' || (typeof mid === 'string' && /^\d{1,20}$/.test(mid)))) {
    return { kind: 'text', chatId: id, text, messageId: String(mid) };
  }
  return { kind: 'ignore', chatId: id };
}

/** The link a customer opens to receive the store's messages on Bale. */
export function baleInviteLink(code, env = process.env) {
  const bot = (env.BALE_BOT_USERNAME ?? '').replace(/^@/, '');
  return bot && CODE.test(code) ? `https://ble.ir/${bot}?start=${code}` : null;
}

export function baleEnabled(env = process.env) {
  return env.BALE_ENABLED === 'true' && !!env.BALE_BOT_TOKEN;
}

/** Sends one text; never throws for a Bale-side failure (the outbox falls back to SMS). */
export function baleProvider({ token, fetchImpl = fetch, baseUrl = 'https://tapi.bale.ai' }) {
  if (!token) throw new Error('BALE_BOT_TOKEN is required');
  return {
    name: 'bale',
    /** replyMarkup (0163): Bale's reply keyboard, e.g. { keyboard: [[{ text: 'ثبت' }]], resize_keyboard: true } */
    async send({ chatId, text, replyMarkup = undefined }) {
      try {
        const res = await fetchImpl(`${baseUrl}/bot${encodeURIComponent(token)}/sendMessage`, {
          method: 'POST', headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ chat_id: chatId, text, ...(replyMarkup ? { reply_markup: replyMarkup } : {}) }), signal: AbortSignal.timeout(15_000),
        });
        const json = await res.json().catch(() => null);
        const mid = json?.result?.message_id;
        if (res.ok && json?.ok === true && mid !== undefined) return { ok: true, providerMessageId: `${chatId}:${mid}` };
        return { ok: false, error: `bale: HTTP ${res.status} ${json?.description ?? ''}`.trim() };
      } catch (e) {
        return { ok: false, error: `bale: ${e.message}` };
      }
    },
  };
}
