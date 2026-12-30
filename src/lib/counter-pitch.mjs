// «شماره مشتری با انگیزه خود مشتری»: what the store really gives a customer for their number, said at the till and on
// a printed counter card. Only what is on in this store is said (GR-05: nothing promised that does not happen); an SMS
// is always «if you want» (receipts go only to customers who agreed). Pure (tests/counter-pitch.test.mjs).
const fa = (n) => Number(n).toLocaleString('fa-IR');

/**
 * @param {{ loyalty: boolean, toman_per_point: number, point_value_toman: number, max_points_per_invoice?: number | null, receipt: boolean }} s
 * @returns {{ say: string | null, benefits: string[] }}
 */
export function counterPitch(s) {
  const benefits = [];
  if (s.loyalty) {
    benefits.push(Number(s.point_value_toman) > 0
      ? `امتیاز باشگاه: هر ${fa(s.toman_per_point)} تومان خرید یک امتیاز، و هر امتیاز ${fa(s.point_value_toman)} تومان در خریدهای بعد`
      : `امتیاز باشگاه: هر ${fa(s.toman_per_point)} تومان خرید یک امتیاز`);
    if (s.max_points_per_invoice != null) benefits[0] += `، تا سقف ${fa(s.max_points_per_invoice)} امتیاز در هر خرید`;
  }
  if (s.receipt) benefits.push('رسید خرید با پیامک، اگر بخواهید');
  if (!benefits.length) return { say: null, benefits };
  const parts = [s.loyalty ? 'امتیاز این خرید برایتان ثبت شود' : null, s.receipt ? 'اگر خواستید رسیدش پیامک شود' : null].filter(Boolean);
  return { say: `شماره همراهتان را بفرمایید تا ${parts.join(' و ')}.`, benefits };
}

/** The share of the last 30 days' sales that carry a customer, in words (null when there were none). */
export function phoneShareLine(withPhone, total) {
  if (!(Number(total) > 0)) return null;
  const pct = Math.round((Number(withPhone) / Number(total)) * 100);
  return `${fa(pct)}٪ فروش‌های ۳۰ روز اخیر با شماره مشتری ثبت شده (${fa(withPhone)} از ${fa(total)})${pct < 50 ? '؛ بقیه شماره همراه معتبر در پرونده ندارند' : ''}.`;
}
