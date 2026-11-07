// How old the store's latest sale is, said plainly, so a store that stopped recording sales knows what that does to
// the suggestions and the goal. Pure (tests/freshness.test.mjs). Days are business days in Tehran, against the app's
// analysis date (a demo pinned to a past date does not alarm).
const fa = (n) => Number(n).toLocaleString('fa-IR');
const tehranDate = (iso) => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date(iso));

/** null when fresh (a sale today or yesterday) or the store never sold; else { days, text } */
export function staleSales(lastPurchaseAt, asOf, minDays = 2) {
  if (!lastPurchaseAt || !asOf) return null;
  const days = Math.round((Date.parse(`${asOf}T00:00:00Z`) - Date.parse(`${tehranDate(lastPurchaseAt)}T00:00:00Z`)) / 86_400_000);
  if (!(days >= minDays)) return null;
  return { days, text: `${fa(days)} روز است فروشی ثبت نشده. تا فروش‌ها نیاید، پیشنهادها، هدف و هشدار موجودی همان روز آخر را نشان می‌دهند.` };
}
