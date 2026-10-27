import 'server-only';
import { withPublicActions } from './db';
import { accessTokenFor, codeHmac, emailKey, ipKey, newCode, newRefreshToken, REFRESH_DAYS, sendLoginCode, tokenHash } from './local-auth.mjs';

/**
 * The local login's database side (migration 0115): every call runs as app_public_actions, which may execute
 * exactly the four login functions; codes and tokens reach the database only as HMAC / sha256.
 */
export type CodeResult = 'sent' | 'rate' | 'unavailable';

/** Step 1 (an email or a +98 number, normalized). Unknown or disabled ones get 'sent' too: the page never tells whether an account exists. */
export async function requestLocalCode(email: string, ip: string | null): Promise<CodeResult> {
  const code = newCode();
  const status: string = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_auth_request_code($1, $2, $3, $4) AS s', [emailKey(email), email, codeHmac(email, code), ipKey(ip)])).rows[0].s);
  if (status === 'rate') return 'rate';
  if (status !== 'send') return 'sent';
  const r = await sendLoginCode(email, code);
  if (!r.ok) console.error(`login email failed: ${r.error}`);
  return r.ok ? 'sent' : 'unavailable';
}

export interface LocalSession { accessToken: string; refreshToken: string; expiresIn: number; newStore?: boolean }

/** Step 2: the code → a session; null for a wrong or expired code, 'no_store' without an active membership. */
export async function verifyLocalCode(email: string, code: string): Promise<LocalSession | null | 'no_store'> {
  const refresh = newRefreshToken();
  const r = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_auth_verify_code($1, $2, $3, $4) AS r', [email, codeHmac(email, code), tokenHash(refresh), REFRESH_DAYS])).rows[0].r);
  if (!r?.ok) return null;
  const access = accessTokenFor(r.user_id, r.claims);
  if (!access) { await logoutLocal(refresh); return 'no_store'; }
  return { accessToken: access, refreshToken: refresh, expiresIn: 3600, newStore: r.new_store === true };
}

/** Rotates the refresh token; the membership is read again (a removed member is out). 'busy': a parallel request just did. */
export async function refreshLocal(oldToken: string): Promise<LocalSession | null | 'busy'> {
  const next = newRefreshToken();
  const r = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_auth_refresh($1, $2, $3) AS r', [tokenHash(oldToken), tokenHash(next), REFRESH_DAYS])).rows[0].r);
  if (r?.busy) return 'busy';
  if (!r?.ok) return null;
  const access = accessTokenFor(r.user_id, r.claims);
  if (!access) { await logoutLocal(next); return null; }
  return { accessToken: access, refreshToken: next, expiresIn: 3600 };
}

export async function logoutLocal(token: string): Promise<void> {
  await withPublicActions((db) => db.query('SELECT public.local_auth_logout($1)', [tokenHash(token)]));
}

/** Signup (0116, 0120): by phone and/or email; the code goes to the phone when there is one. Returns where it went. */
export async function requestSignup(phone: string | null, email: string | null, storeName: string, ip: string | null): Promise<{ r: CodeResult; to: string }> {
  const to = phone ?? email!;
  const code = newCode();
  const status: string = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_signup_request_v2($1, $2, $3, $4, $5, $6) AS s', [emailKey(to), phone, email, storeName, codeHmac(to, code), ipKey(ip)])).rows[0].s);
  if (status === 'rate') return { r: 'rate', to };
  if (status !== 'send') return { r: 'sent', to };
  const r = await sendLoginCode(to, code);
  if (!r.ok) console.error(`signup code failed: ${r.error}`);
  return { r: r.ok ? 'sent' : 'unavailable', to };
}

export const signupEnabled = () => process.env.AUTH_PROVIDER === 'local' && process.env.SIGNUP_ENABLED === 'true';
