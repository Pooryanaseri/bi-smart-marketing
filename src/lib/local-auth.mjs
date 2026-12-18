// Email one-time-code login without Supabase (AUTH_PROVIDER=local, migration 0115). Pure helpers and the email;
// the database calls are in src/lib/local-session.ts. Secrets: JWT_SECRET (signs access tokens, keys the HMACs), SMTP_URL.
import { createHash, createHmac, randomBytes, randomInt, randomUUID } from 'node:crypto';
import { appendFileSync, mkdirSync } from 'node:fs';
import path from 'node:path';
import { signHs256 } from './session-tokens.mjs';
import { sendMail } from './smtp.mjs';
import { providerFromEnv } from '../../scripts/lib/sms-providers.mjs';
import { FA_DIGITS, latinDigit } from './digits.mjs';
import { BRAND } from './brand.mjs';

export const LOCAL_ISSUER = 'local-auth';
export const ACCESS_TTL_S = 3600;
export const REFRESH_DAYS = 7;

/** Which login the app uses: 'local', 'supabase' or null (none configured). */
export function authProvider(env = process.env) {
  if (env.AUTH_PROVIDER === 'local') return 'local';
  return env.SUPABASE_URL?.trim() && env.SUPABASE_ANON_KEY?.trim() ? 'supabase' : null;
}

/** The token signing secret: JWT_SECRET, or SESSION_SECRET under the name many hosting templates use. */
export const jwtSecretOf = (env = process.env) => (env.JWT_SECRET?.trim() || env.SESSION_SECRET?.trim() || '');
const secretOf = (env) => {
  const s = jwtSecretOf(env);
  if (s.length < 32) throw new Error('JWT_SECRET (>= 32 characters) is required for the local login');
  return s;
};
const hmac = (secret, v) => createHmac('sha256', secret).update(v).digest('hex');

const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,255}\.[^\s@]{2,}$/;
const latin = (v) => String(v ?? '').replace(FA_DIGITS, latinDigit);

/** A mobile number as the database stores it (app.normalize_phone): +989xxxxxxxxx, or null. */
export function normalizePhone(raw) {
  const d = latin(raw).replace(/[^0-9+]/g, '');
  if (/^\+989\d{9}$/.test(d)) return d;
  if (/^00989\d{9}$/.test(d)) return `+${d.slice(2)}`;
  if (/^989\d{9}$/.test(d)) return `+${d}`;
  if (/^09\d{9}$/.test(d)) return `+98${d.slice(1)}`;
  if (/^9\d{9}$/.test(d)) return `+98${d}`;
  return null;
}

/** What someone typed to log in (0120): an email or a mobile number, normalized; null when it is neither. */
export function loginIdentifier(raw) {
  const s = latin(raw).trim();
  if (s.includes('@')) return EMAIL_RE.test(s.toLowerCase()) ? { kind: 'email', value: s.toLowerCase() } : null;
  const p = normalizePhone(s);
  return p ? { kind: 'phone', value: p } : null;
}

/** How a number is shown back to its owner: 0912 345 6789. */
export const displayIdentifier = (v) => (String(v).startsWith('+98') ? `0${v.slice(3, 6)} ${v.slice(6, 9)} ${v.slice(9)}` : v);

/** A 6-digit code from the system's secure random source. */
export const newCode = () => String(randomInt(0, 1_000_000)).padStart(6, '0');
/** What the database stores instead of the code: keyed by JWT_SECRET, so a stolen table cannot be brute-forced. */
export const codeHmac = (email, code, env = process.env) => hmac(secretOf(env), `code:${email}:${code}`);
export const emailKey = (email, env = process.env) => hmac(secretOf(env), `email:${email}`);
export const ipKey = (ip, env = process.env) => (ip ? hmac(secretOf(env), `ip:${ip}`) : null);
export const newRefreshToken = () => randomBytes(32).toString('base64url');
export const tokenHash = (t) => createHash('sha256').update(String(t)).digest('hex');

/** An access token for the claims the database gave (custom_access_token_hook), or null without a store. */
export function accessTokenFor(userId, claims, env = process.env) {
  const session = typeof claims?.session_family === 'string' ? { session_family: claims.session_family } : {};
  if (claims?.kimia_team === true && !claims.seller_id && !claims.seller_role)
    return signHs256({ sub: userId, role: 'authenticated', aud: 'authenticated', iss: LOCAL_ISSUER, kimia_team: true, ...session }, secretOf(env), ACCESS_TTL_S);
  if (typeof claims?.seller_id !== 'string') return null;
  const role = ['owner', 'staff', 'support'].includes(claims.seller_role) ? claims.seller_role : undefined;   // 0183: support
  return signHs256({ sub: userId, role: 'authenticated', aud: 'authenticated', iss: LOCAL_ISSUER, seller_id: claims.seller_id,
    ...(role ? { seller_role: role } : {}), ...session }, secretOf(env), ACCESS_TTL_S);
}

/** The login email, in Persian; the 10 minutes are the code's real lifetime. */
export function loginEmail(code, store = BRAND.name) {
  return {
    subject: `کد ورود: ${code}`,
    text: `کد ورود شما به ${store}: ${code}\n\nاین کد ۱۰ دقیقه اعتبار دارد و فقط یک بار به کار می‌رود.\nاگر شما درخواست نکرده‌اید، این ایمیل را نادیده بگیرید؛ بدون کد کسی وارد نمی‌شود.`,
  };
}

/** The SMS (0120): short, one segment, the service line when there is one (SMS_SERVICE_SENDER). */
/**
 * A service SMS (a code, not marketing) to a +98 number through the service line. Never throws.
 * The sandbox is refused in production (it would record real phones as sent).
 */
export async function sendServiceSms(to, text, purpose = 'service', env = process.env) {
  if (env.NODE_ENV === 'production' && (!env.SMS_PROVIDER || env.SMS_PROVIDER === 'sandbox')) return { ok: false, error: `SMS_PROVIDER is not set for ${purpose} codes` };
  try {
    const p = providerFromEnv(env, { purpose: 'service' });
    const r = await p.send({ to: `0${String(to).slice(3)}`, text, idempotencyKey: `${purpose}-${randomUUID()}` });
    return r.ok ? { ok: true } : { ok: false, error: String(r.error ?? 'sms failed') };
  } catch (e) { return { ok: false, error: String(e?.message ?? e) }; }
}

/** The gift claim's code (0130): which store it is for, so a forwarded code is recognised. */
export const giftSms = (code, store) => `کد دریافت هدیه ${store}: ${code}\nاعتبار: ۱۰ دقیقه. این کد را به کسی ندهید.`;

export const loginSms = (code) => `کد ورود: ${code}\nاعتبار: ۱۰ دقیقه. این کد را به کسی ندهید.`;

/**
 * Sends the code: by SMS to a mobile number (+98…), else by email. Without SMTP_URL / SMS_PROVIDER outside
 * production, it is written to a local outbox file (development). Never throws.
 */
export async function sendLoginCode(to, code, env = process.env) {
  if (String(to).startsWith('+98')) return sendServiceSms(to, loginSms(code), 'login', env);
  const { subject, text } = loginEmail(code);
  if (!env.SMTP_URL) {
    if (env.NODE_ENV === 'production') return { ok: false, error: 'SMTP_URL is not set' };
    const file = path.resolve(env.MAIL_SANDBOX_FILE ?? '.outbox/mail.jsonl');
    mkdirSync(path.dirname(file), { recursive: true });
    appendFileSync(file, `${JSON.stringify({ at: new Date().toISOString(), to, subject, text })}\n`);
    return { ok: true };
  }
  if (!env.MAIL_FROM) return { ok: false, error: 'MAIL_FROM is not set' };
  return sendMail({ url: env.SMTP_URL, from: env.MAIL_FROM, to, subject, text, hostname: new URL(env.APP_BASE_URL ?? 'http://localhost').hostname });
}
