import 'server-only';
import { createHmac, timingSafeEqual } from 'node:crypto';
import { cookies } from 'next/headers';

export const SESSION_COOKIE = 'bi_session';

/** Claims we rely on. seller_id is set by the auth server, never by the client. */
export interface TenantClaims {
  sub: string;
  role: 'authenticated';
  seller_id: string;
  /** Human role inside the seller. Only 'owner' may approve campaigns (GR-07). */
  seller_role?: 'owner' | 'staff';
  exp: number;
  iat: number;
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function secret(): Buffer {
  const s = process.env.JWT_SECRET;
  if (!s || s.length < 32) {
    throw new Error('JWT_SECRET is missing or shorter than 32 characters');
  }
  return Buffer.from(s, 'utf8');
}

const b64url = (buf: Buffer | string) => Buffer.from(buf).toString('base64url');

/** HS256 sign. Used only by the dev-login stand-in for a real auth server. */
export function signJwt(claims: Omit<TenantClaims, 'iat' | 'exp'>, ttlSeconds = 8 * 3600): string {
  const now = Math.floor(Date.now() / 1000);
  const header = b64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const payload = b64url(JSON.stringify({ ...claims, iat: now, exp: now + ttlSeconds }));
  const sig = createHmac('sha256', secret()).update(`${header}.${payload}`).digest('base64url');
  return `${header}.${payload}.${sig}`;
}

/** HS256 verify (Supabase legacy JWT secret compatible). Returns null when invalid. */
export function verifyJwt(token: string): TenantClaims | null {
  const parts = token.split('.');
  if (parts.length !== 3) return null;
  const [header, payload, sig] = parts;
  try {
    const h = JSON.parse(Buffer.from(header, 'base64url').toString('utf8'));
    if (h.alg !== 'HS256') return null;
    const expected = createHmac('sha256', secret()).update(`${header}.${payload}`).digest();
    const given = Buffer.from(sig, 'base64url');
    if (given.length !== expected.length || !timingSafeEqual(given, expected)) return null;
    const c = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
    if (typeof c.exp !== 'number' || c.exp <= Math.floor(Date.now() / 1000)) return null;
    if (c.role !== 'authenticated' || typeof c.seller_id !== 'string' || !UUID_RE.test(c.seller_id)) return null;
    if (typeof c.sub !== 'string' || c.sub.length === 0) return null;
    if (c.seller_role !== undefined && c.seller_role !== 'owner' && c.seller_role !== 'staff') return null;
    return c as TenantClaims;
  } catch {
    return null;
  }
}

/** Verified claims of the current request, or null when signed out. */
export async function getSessionClaims(): Promise<TenantClaims | null> {
  const token = (await cookies()).get(SESSION_COOKIE)?.value;
  return token ? verifyJwt(token) : null;
}
