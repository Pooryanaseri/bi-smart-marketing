// The subscription's payment gateway (migration 0116). Zarinpal (REST v4), or a sandbox that pays itself (never in
// production). The amount always comes from the database (billing_start), in rial; the browser sends none.
//
//   BILLING_GATEWAY=zarinpal  ZARINPAL_MERCHANT_ID=<36 chars>  [ZARINPAL_BASE_URL=https://payment.zarinpal.com]
//   BILLING_GATEWAY=sandbox   (development: the "payment" succeeds at once)
import { randomBytes } from 'node:crypto';
import { INDUSTRIES } from './business-profile.mjs';

/** Subscription lengths on sale (the database accepts the same three, 0119). */
export const MONTHS = [3, 6, 12];

/** Which gateway, or null (billing off). The sandbox is refused in production. */
export function gatewayName(env = process.env) {
  if (env.BILLING_GATEWAY === 'zarinpal') return env.ZARINPAL_MERCHANT_ID?.trim() ? 'zarinpal' : null;
  if (env.BILLING_GATEWAY === 'sandbox') return env.NODE_ENV === 'production' ? null : 'sandbox';
  return null;
}

/**
 * The gateway: request(amountRial, description, callbackUrl) → { ok, authority, payUrl } | { ok: false, error };
 * verify(authority, amountRial) → { ok, refId } | { ok: false, error }. Never throws.
 */
export function gatewayFromEnv(env = process.env, fetchImpl = fetch) {
  const name = gatewayName(env);
  if (name === 'sandbox') {
    return {
      name,
      async request(_amount, _desc, callbackUrl) {
        const authority = `sandbox_${randomBytes(12).toString('hex')}`;
        return { ok: true, authority, payUrl: `${callbackUrl}?Authority=${authority}&Status=OK` };
      },
      async verify(authority) { return { ok: true, refId: `SANDBOX-${authority.slice(8, 16)}` }; },
    };
  }
  if (name === 'zarinpal') return zarinpal({ merchantId: env.ZARINPAL_MERCHANT_ID.trim(), baseUrl: env.ZARINPAL_BASE_URL, fetchImpl });
  return null;
}

export function zarinpal({ merchantId, baseUrl = 'https://payment.zarinpal.com', fetchImpl = fetch }) {
  const base = (baseUrl || 'https://payment.zarinpal.com').replace(/\/$/, '');
  const post = async (path, body) => {
    const res = await fetchImpl(`${base}/pg/v4/payment/${path}.json`, {
      method: 'POST', headers: { 'content-type': 'application/json', accept: 'application/json' },
      body: JSON.stringify({ merchant_id: merchantId, ...body }), signal: AbortSignal.timeout(20_000),
    });
    const j = await res.json().catch(() => null);
    return j?.data && !Array.isArray(j.data) ? j.data : { code: j?.errors?.code ?? res.status, message: j?.errors?.message };
  };
  const err = (e) => String(e?.message ?? e).split(merchantId).join('***').slice(0, 200);
  return {
    name: 'zarinpal',
    async request(amountRial, description, callbackUrl) {
      try {
        const d = await post('request', { amount: amountRial, currency: 'IRR', description, callback_url: callbackUrl });
        if (d.code !== 100 || typeof d.authority !== 'string') return { ok: false, error: `zarinpal request ${d.code}` };
        return { ok: true, authority: d.authority, payUrl: `${base}/pg/StartPay/${encodeURIComponent(d.authority)}` };
      } catch (e) { return { ok: false, error: err(e) }; }
    },
    async verify(authority, amountRial) {
      try {
        const d = await post('verify', { amount: amountRial, authority });
        // 101: verified before (the payer came back twice) — still a payment
        if ((d.code !== 100 && d.code !== 101) || d.ref_id == null) return { ok: false, error: `zarinpal verify ${d.code}` };
        return { ok: true, refId: String(d.ref_id) };
      } catch (e) { return { ok: false, error: err(e), retry: true }; }   // no answer: the payment may be done; ask again later
    },
  };
}

/** Days from now to a date, rounded up (0 when past). */
export function daysLeft(iso, now = new Date()) {
  if (!iso) return 0;
  return Math.max(0, Math.ceil((new Date(iso).getTime() - now.getTime()) / 86_400_000));
}

// ---- subscription tiers and the success fee (0178) -----------------------------------------------------------------

/** What each support level includes (shown with the tier; the operator delivers it). */
export const SUPPORT_FA = {
  // 0184: every tier has a supporter; on «پایه» the supporter watches and follows up and enters no data
  monitor: { title: 'پشتیبان ناظر', includes: ['همه ابزارهای آپ و هدف سود', 'دستیار بله و گزارش صبح',
    'پشتیبان پیشرفت هدف را دنبال می‌کند و کارهای عقب‌مانده را یادآوری می‌کند (داده وارد نمی‌کند)'] },
  standard: { title: 'پشتیبان همراه', includes: ['همه موارد «پایه»', 'با اجازه شما، پشتیبان مشتری‌ها و فاکتورها را وارد می‌کند',
    'راه‌اندازی و ورود داده با کمک پشتیبان', 'یک تماس بازبینی هدف سود در هر ماه', 'پاسخ در همان روز کاری'] },
  dedicated: { title: 'پشتیبان اختصاصی', includes: ['همه موارد «همراه»', 'پشتیبان اختصاصی و بازبینی هفتگی', 'آماده کردن کمپین‌ها و پیشنهادها برای تأیید شما', 'پاسخ سریع در ساعات کاری'] },
};

/**
 * The success fee of a goal period, the same rule as public.success_fees_settle: extra = actual − baseline (≥ 0);
 * factor 0 under 80% of the target, ½ from 80% to 100%, 1 from 100%; fee = extra × rate × factor, to 1,000 toman,
 * at most cap × the fixed part paid. Amounts in toman.
 */
export function successFee({ actual, baseline, target, ratePct, capMultiple, fixedToman }) {
  const extra = Math.max(Number(actual) - Number(baseline), 0);
  const achievement = Number(target) > 0 ? Number(actual) / Number(target) : 0;
  const factor = achievement >= 1 ? 1 : achievement >= 0.8 ? 0.5 : 0;
  const uncapped = Math.round(extra * Number(ratePct) / 100 * factor / 1000) * 1000;
  const cap = Math.round(Number(fixedToman) * Number(capMultiple));
  return { extra, achievement, factor, uncapped, cap, fee: Math.min(uncapped, cap) };
}

const fa = (n) => Math.round(Number(n)).toLocaleString('fa-IR');
const faDec = (n) => Number(n).toLocaleString('fa-IR', { maximumFractionDigits: 2 });

/** One line of a tier's success-fee terms, for the billing page. */
export function successTermsText(plan) {
  if (plan.success_rate_pct == null) return null;
  return `سهم موفقیت: ${faDec(plan.success_rate_pct)}٪ از سود خالصی که بالاتر از روند خود فروشگاه به دست آمد؛ `
    + 'زیر ۸۰٪ هدف هیچ، از ۸۰ تا ۱۰۰٪ نصف، از ۱۰۰٪ کامل؛ '
    + `حداکثر ${faDec(plan.success_cap_multiple)} برابر مبلغ ثابتِ پرداخت‌شده.`;
}

export const FEE_STATUS_FA = { none: 'بدون سهم', due: 'قابل پرداخت', paid: 'پرداخت‌شده', waived: 'بخشیده‌شده' };

/** Why a settled fee came out as it did, in one honest line (GR-09). */
export function feeWhyText(f) {
  if (f.evidence?.reason === 'no_goal') return 'برای این دوره هدف سود هم‌اندازه تعیین نشده بود؛ سهم موفقیتی گرفته نمی‌شود.';
  const pct = fa(Number(f.achievement) * 100);
  const head = `سود خالص دوره ${fa(f.actual)} تومان؛ روند خود فروشگاه ${fa(f.baseline)}؛ بیشتر از روند ${fa(f.extra)}؛ ${pct}٪ هدف (${fa(f.target)}).`;
  if (Number(f.factor) === 0) return `${head} زیر ۸۰٪ هدف: سهمی گرفته نمی‌شود.`;
  const part = Number(f.factor) === 1 ? 'کامل' : 'نصف';
  const capped = Number(f.evidence?.uncapped_toman ?? 0) > Number(f.fee_toman) ? ` (به سقف ${fa(f.cap_toman)} رسید)` : '';
  return `${head} سهم ${part}: ${faDec(f.rate_pct)}٪ × ${part === 'نصف' ? '½ × ' : ''}${fa(f.extra)} = ${fa(f.fee_toman)} تومان${capped}.`;
}

// ---- store size (0180) --------------------------------------------------------------------------------------------

/** Why the store is in its size band, in one line (GR-09): the app's own count of valid invoices, never a typed figure. */
export function sizeText(size) {
  if (!size) return null;
  const x = faDec(size.multiplier);
  if (size.basis === 'new_store') {
    return `اندازه فروشگاه: ${size.name_fa} (ضریب ${x}) — هنوز سابقه فروش کافی ثبت نشده است (${fa(size.invoices)} فاکتور).`;
  }
  const span = size.basis === 'short_history' ? `${fa(size.days)} روز گذشته` : '۹۰ روز گذشته';
  // 0181: when the item lines say more than the invoices (several purchases in one invoice), they count
  const counted = size.measured_by === 'lines'
    ? `${fa(size.invoices)} فاکتور ولی ${fa(size.lines)} ردیف کالا (هر ${faDec(size.lines_per_invoice)} ردیف یک فاکتور${size.industry && INDUSTRIES[size.industry] ? ` در صنف ${INDUSTRIES[size.industry]}` : ''}: ${fa(size.equivalent_invoices)})`
    : `${fa(size.invoices)} فاکتور معتبر`;
  return `اندازه فروشگاه: ${size.name_fa} (ضریب ${x}) — ${counted} در ${span}، یعنی ماهانه حدود ${fa(size.monthly_invoices)} فاکتور.`;
}

// ---- the recommended tier (support need, not price) -----------------------------------------------------------------

/**
 * Which tier fits the store, from what it needs help with — never from what it can pay (the price is the size's).
 * Signals (null = unknown, not counted): minutes = the owner's minutes a day for the goal's work; sold / noCost =
 * products sold in 90 days and how many of them have no purchase price; customers / reachable = customers and those
 * with a number and SMS consent; unusedTools = goal tools with a potential the store has not used in 90 days;
 * members = active logins; band = the store's size band.
 * Needs: little time (< 30 minutes a day), purchase prices missing (> 20% of 5+ sold products), customers out of reach
 * (< 50% of 20+), tools left unused (3+). None → «پایه»; one or more → «همراه»; a large store or a team of 4+ with
 * two needs or more → «ویژه». Every reason with its number (GR-09).
 */
export function recommendTier(s) {
  const needs = [];
  if (s.minutes != null && s.minutes < 30) needs.push({ key: 'time', text: `وقت روزانه شما برای کارهای هدف ${fa(s.minutes)} دقیقه است؛ پشتیبان بخشی از کار را برمی‌دارد.` });
  if (s.sold >= 5 && s.noCost / s.sold > 0.2) needs.push({ key: 'cost', text: `${fa(s.noCost)} کالا از ${fa(s.sold)} کالای فروخته‌شده قیمت خرید ندارد؛ بدون آن سود درست حساب نمی‌شود و پشتیبان در ورودش کمک می‌کند.` });
  if (s.customers >= 20 && s.reachable / s.customers < 0.5) needs.push({ key: 'reach', text: `فقط ${fa(s.reachable)} نفر از ${fa(s.customers)} مشتری شماره و اجازه پیامک دارند؛ جمع کردن آن‌ها کار پشتیبان است.` });
  if (s.unusedTools != null && s.unusedTools >= 3) needs.push({ key: 'tools', text: `${fa(s.unusedTools)} ابزار هدف سود که برای شما سود دارد هنوز استفاده نشده است.` });
  const big = s.band === 'large' || s.members >= 4;
  const tier = needs.length === 0 ? 'base' : big && needs.length >= 2 ? 'premium' : 'support';
  const why = needs.length === 0
    ? ['داده فروشگاه کامل است و ابزارها را خودتان به کار می‌برید؛ «پایه» کافی است.']
    : needs.map((n) => n.text);
  if (tier === 'premium') why.push(s.band === 'large' ? 'فروشگاه شما در اندازه «بزرگ» است؛ پشتیبان اختصاصی کار را جلو می‌برد.' : `${fa(s.members)} نفر با آپ کار می‌کنند؛ پشتیبان اختصاصی هماهنگی را ساده می‌کند.`);
  if (s.minutes == null) why.push('وقت روزانه‌تان را در صفحه «هدف سود» ننوشته‌اید؛ اگر وقت کمی دارید، یک سطح بالاتر را در نظر بگیرید.');
  return { tier, needs: needs.map((n) => n.key), why };
}
