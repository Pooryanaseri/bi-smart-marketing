// «تصمیم در بله» (0175+): the owner sees what waits for their approval (campaigns, bundles) and decides from the chat,
// with the same check as the app (decide_campaign / decide_bundle, as that owner). Pure (tested).
const fa = (v) => new Intl.NumberFormat('fa-IR').format(Math.round(Number(v)));
const toman = (v) => `${fa(v)} تومان`;
const LIST = /^\s*(تصمیم[‌ ]?ها|تصمیم|کارهای منتظر|منتظر تأیید|منتظر تایید)\s*$/;
const DECIDE = /^\s*(تأیید|تایید|رد)\s+([0-9a-f]{6})\s*$/i;
export const KINDS = ['campaign', 'bundle'];

/** The item's code: the first 6 hex digits of its id — not a list number, so a changed list never decides another item. */
export const codeOf = (id) => String(id).replace(/-/g, '').slice(0, 6).toLowerCase();

/** @returns {null | { kind: 'list' } | { kind: 'decide', approve: boolean, code: string }} */
export function decisionIntent(text) {
  const s = String(text ?? '').replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)));
  if (LIST.test(s)) return { kind: 'list' };
  const m = s.match(DECIDE);
  return m ? { kind: 'decide', approve: m[1] !== 'رد', code: m[2].toLowerCase() } : null;
}

/** The waiting items in plain words, each with what saying yes does, its expected profit and its code. */
export function decisionsText(items, store) {
  if (!items.length) return `در ${store} چیزی منتظر تأیید شما نیست.`;
  const lines = items.slice(0, 5).map((i, k) => [
    `${fa(k + 1)}. ${i.title}`,
    i.summary ? `   ${i.summary}` : null,
    i.expectedProfit != null ? `   سود اضافه مورد انتظار: ${toman(i.expectedProfit)}` : null,
    `   کد: ${codeOf(i.id)}`,
  ].filter(Boolean).join('\n'));
  const more = items.length > 5 ? `\n… و ${fa(items.length - 5)} مورد دیگر در اپ.` : '';
  return `منتظر تأیید شما در ${store}:\n${lines.join('\n')}${more}\nبرای هر کدام «تأیید کد» یا «رد کد» بفرستید؛ مثلاً «تأیید ${codeOf(items[0].id)}». جزئیات کامل در اپ.`;
}

/** Buttons: approve / reject for the first three, and the list again. */
export function decisionsKeyboard(items) {
  const rows = items.slice(0, 3).map((i) => [{ text: `تأیید ${codeOf(i.id)}` }, { text: `رد ${codeOf(i.id)}` }]);
  return { keyboard: [...rows, [{ text: 'تصمیم‌ها' }]], resize_keyboard: true, one_time_keyboard: true };
}

export function decidedText(item, approve) {
  return approve ? `تأیید شد: ${item.title}. ادامه کار مثل تأیید در اپ است.` : `رد شد: ${item.title}. دلیل «رد از بله» ثبت شد؛ در اپ می‌توانید دلیل دقیق‌تر بنویسید.`;
}
