// Unsubscribe-link tokens, shared by the outbox worker (Node) and the app.
// token = base64url(log uuid bytes) "." base64url(HMAC-SHA256(secret, log id))[0..22]
// The token identifies one sent message; the server re-verifies it before
// calling opt_out_by_log, so a guessed uuid alone cannot opt anyone out.
import { createHmac, timingSafeEqual } from 'node:crypto';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

function mac(logId, secret) {
  return createHmac('sha256', secret).update(`opt-out:${logId}`).digest('base64url').slice(0, 22);
}

function requireSecret(secret) {
  if (typeof secret !== 'string' || secret.length < 32) throw new Error('OPT_OUT_SECRET must be at least 32 characters');
}

export function createOptOutToken(logId, secret) {
  requireSecret(secret);
  if (!UUID_RE.test(logId)) throw new Error('invalid log id');
  const id = Buffer.from(logId.replaceAll('-', ''), 'hex').toString('base64url');
  return `${id}.${mac(logId, secret)}`;
}

/** Returns the log id when the token is authentic, otherwise null. */
export function verifyOptOutToken(token, secret) {
  requireSecret(secret);
  if (typeof token !== 'string') return null;
  const [id, sig] = token.split('.');
  if (!id || !sig || id.length !== 22 || sig.length !== 22) return null;
  const hex = Buffer.from(id, 'base64url').toString('hex');
  if (hex.length !== 32) return null;
  const logId = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  const expected = Buffer.from(mac(logId, secret));
  const given = Buffer.from(sig);
  return given.length === expected.length && timingSafeEqual(given, expected) ? logId : null;
}

/**
 * Message body + the store's link when it set one (a short per-message code, 0095) + the mandatory opt-out line
 * (CLAUDE.md §9).
 */
export function renderMessage(text, { baseUrl, logId, secret, linkCode = null, optOutKeyword = null }) {
  const base = baseUrl.replace(/\/$/, '');
  const link = linkCode ? `\n${base}/r/${linkCode}` : '';
  // advertising lines usually also take a reply keyword (e.g. «لغو۱۱»; SMS_OPT_OUT_KEYWORD, 0099), handled by the panel
  const keyword = optOutKeyword ? ` یا ارسال «${optOutKeyword}»` : '';
  return `${text}${link}\nلغو دریافت پیام: ${base}/u/${createOptOutToken(logId, secret)}${keyword}`;
}
