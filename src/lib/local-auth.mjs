// Email one-time-code login without Supabase (AUTH_PROVIDER=local, migration 0115). Pure helpers and the email;
// the database calls are in src/lib/local-session.ts. Secrets: JWT_SECRET (signs access tokens, keys the HMACs), SMTP_URL.
import { createHash, createHmac, randomBytes, randomInt } from 'node:crypto';
import { appendFileSync, mkdirSync } from 'node:fs';
import path from 'node:path';
import { signHs256 } from './session-tokens.mjs';
import { sendMail } from './smtp.mjs';

export const LOCAL_ISSUER = 'local-auth';
export const ACCESS_TTL_S = 3600;
export const REFRESH_DAYS = 7;

/** Which login the app uses: 'local', 'supabase' or null (none configured). */
export function authProvider(env = process.env) {
  if (env.AUTH_PROVIDER === 'local') return 'local';
  return env.SUPABASE_URL?.trim() && env.SUPABASE_ANON_KEY?.trim() ? 'supabase' : null;
}

const secretOf = (env) => {
  const s = env.JWT_SECRET ?? '';
  if (s.length < 32) throw new Error('JWT_SECRET (>= 32 characters) is required for the local login');
  return s;
};
const hmac = (secret, v) => createHmac('sha256', secret).update(v).digest('hex');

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
  if (typeof claims?.seller_id !== 'string') return null;
  const role = claims.seller_role === 'owner' || claims.seller_role === 'staff' ? claims.seller_role : undefined;
  return signHs256({ sub: userId, role: 'authenticated', aud: 'authenticated', iss: LOCAL_ISSUER, seller_id: claims.seller_id,
    ...(role ? { seller_role: role } : {}) }, secretOf(env), ACCESS_TTL_S);
}

/** The login email, in Persian; the 10 minutes are the code's real lifetime. */
export function loginEmail(code, store = 'هوش تجاری فروشگاه') {
  return {
    subject: `کد ورود: ${code}`,
    text: `کد ورود شما به ${store}: ${code}\n\nاین کد ۱۰ دقیقه اعتبار دارد و فقط یک بار به کار می‌رود.\nاگر شما درخواست نکرده‌اید، این ایمیل را نادیده بگیرید؛ بدون کد کسی وارد نمی‌شود.`,
  };
}

/**
 * Sends the code. Without SMTP_URL outside production, the email is written to .outbox/mail.jsonl (development).
 */
export async function sendLoginCode(to, code, env = process.env) {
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
