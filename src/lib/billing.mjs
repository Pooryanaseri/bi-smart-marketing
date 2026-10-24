// The subscription's payment gateway (migration 0116). Zarinpal (REST v4), or a sandbox that pays itself (never in
// production). The amount always comes from the database (billing_start), in rial; the browser sends none.
//
//   BILLING_GATEWAY=zarinpal  ZARINPAL_MERCHANT_ID=<36 chars>  [ZARINPAL_BASE_URL=https://payment.zarinpal.com]
//   BILLING_GATEWAY=sandbox   (development: the "payment" succeeds at once)
import { randomBytes } from 'node:crypto';

/** Months on sale and their Persian labels (the database accepts the same three). */
export const MONTHS = [1, 3, 12];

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
