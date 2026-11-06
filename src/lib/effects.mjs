// «اثر کارها روی هدف»: what the store's actions of the last 30 days brought, said against this month's goal, so the
// owner sees what works and does more of it. Two kinds of figure, never mixed up (GR-09; an organic purchase is never
// credited to an action): campaigns measured against their comparison group (extra profit), and personal messages
// (who bought within 14 days: not measured, and the line says so). Pure (tests/effects.test.mjs).
import { toman } from './explain.mjs';

const fa = (n) => Math.round(n).toLocaleString('fa-IR');

/**
 * @param {{ kinds: { kind: string, label: string, measured: number, profit: number }[],
 *           messages: { count: number, buyers: number, net_profit: number }, goal: number | null }} x
 * @returns {null | { headline: string, best: string | null, worst: string | null, messages: string | null, pct: number | null }}
 */
export function actionEffects({ kinds, messages, goal }) {
  const measured = kinds.filter((k) => k.measured > 0);
  const total = measured.reduce((s, k) => s + k.profit, 0);
  const sent = messages.count > 0;
  if (!measured.length && !sent) return null;
  const pct = goal && goal > 0 && measured.length ? Math.round((total / goal) * 100) : null;
  const headline = measured.length
    ? total > 0
      ? `کارهای سنجیده‌شده ۳۰ روز اخیر ${toman(total)} سود اضافه آوردند${pct != null ? ` (${fa(pct)}٪ هدف این ماه)` : ''}.`
      : `کارهای سنجیده‌شده ۳۰ روز اخیر سود اضافه‌ای نیاوردند (${toman(total)}).`
    : 'هنوز کاری با گروه مقایسه سنجیده نشده است؛ نتیجه پیام‌ها پایین آمده.';
  const sorted = [...measured].sort((a, b) => b.profit - a.profit);
  const best = sorted[0] && sorted[0].profit > 0 ? `بیشترین سود: ${sorted[0].label} (${toman(sorted[0].profit)})؛ بیشتر از همین را انجام دهید.` : null;
  const last = sorted.at(-1);
  const worst = sorted.length > 1 && last.profit < 0 ? `بی‌سود: ${last.label} (${toman(last.profit)})؛ تکرار نکنید تا علتش روشن شود.` : null;
  const msg = sent
    ? `از ${fa(messages.count)} پیام شخصی، ${fa(messages.buyers)} نفر ظرف ۱۴ روز خرید کردند${messages.buyers ? ` (${toman(messages.net_profit)} سود)` : ''}؛ شاید بعضی بدون پیام هم می‌آمدند.`
    : null;
  return { headline, best, worst, messages: msg, pct };
}
