// Signing for shop order webhooks (migration 0055). No secret is stored in the
// database: each connection's key is derived from SHOP_WEBHOOK_MASTER_KEY, its
// id and secret_version, so rotating = bumping the version.
import { createHash, createHmac, timingSafeEqual } from 'node:crypto';

export function shopWebhookSecret(masterKey, integrationId, version) {
  if (!masterKey || masterKey.length < 32) throw new Error('SHOP_WEBHOOK_MASTER_KEY must be at least 32 characters');
  return createHmac('sha256', masterKey).update(`shop:${integrationId}:${version}`).digest('base64url');
}

const same = (a, b) => {
  const x = Buffer.from(String(a));
  const y = Buffer.from(String(b));
  return x.length === y.length && timingSafeEqual(x, y);
};

/**
 * WooCommerce: X-WC-Webhook-Signature = base64(HMAC-SHA256(raw body, secret)).
 * Generic: X-Signature = "sha256=" + hex(HMAC-SHA256(raw body, secret)).
 */
export function verifyShopSignature(kind, rawBody, headers, secret) {
  const mac = createHmac('sha256', secret).update(rawBody);
  if (kind === 'woocommerce') {
    const given = headers.get('x-wc-webhook-signature');
    return !!given && same(given, mac.digest('base64'));
  }
  const given = headers.get('x-signature');
  return !!given && same(given, `sha256=${mac.digest('hex')}`);
}

/** The provider's delivery id, else a hash of the body (a resend of the same body is then a duplicate). */
export function deliveryId(kind, rawBody, headers) {
  const h = kind === 'woocommerce' ? headers.get('x-wc-webhook-delivery-id') : headers.get('x-delivery-id');
  if (h && /^[\w.:-]{1,200}$/.test(h)) return h;
  return `sha256:${createHash('sha256').update(rawBody).digest('hex')}`;
}
