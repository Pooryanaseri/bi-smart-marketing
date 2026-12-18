// Access-token verification for Supabase Auth (and the dev-login stand-in).
// Pure functions, no Next.js imports, so tests and scripts can use them.
//
// Accepted signatures:
//   ES256 / RS256  Supabase JWT signing keys, public keys from the project's JWKS
//   HS256          Supabase legacy JWT secret (JWT_SECRET), also used by dev login
// Always checked: exp, role = authenticated, aud = authenticated, a seller_id or a team-only marker
// set by the custom access token hook, and (when known) the issuer.
import { createHmac, createPublicKey, timingSafeEqual, verify as cryptoVerify } from 'node:crypto';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
export const DEV_ISSUER = 'dev-login';
// the demo login (0156): accepted only while the operator keeps DEMO_ACCESS_CODE set
export const DEMO_ISSUER = 'demo-login';
const CLOCK_SKEW_S = 30;

const b64url = (v) => Buffer.from(v).toString('base64url');
const decodePart = (p) => JSON.parse(Buffer.from(p, 'base64url').toString('utf8'));

/** HS256 sign (dev login and tests only). */
export function signHs256(claims, secret, ttlSeconds = 8 * 3600, now = Math.floor(Date.now() / 1000)) {
  if (typeof secret !== 'string' || secret.length < 32) throw new Error('JWT_SECRET is missing or shorter than 32 characters');
  const header = b64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const payload = b64url(JSON.stringify({ ...claims, iat: now, exp: now + ttlSeconds }));
  const sig = createHmac('sha256', secret).update(`${header}.${payload}`).digest('base64url');
  return `${header}.${payload}.${sig}`;
}

/** Reads exp without verifying anything — only for deciding when to refresh. */
export function peekExpiry(token) {
  try {
    const exp = decodePart(String(token).split('.')[1]).exp;
    return typeof exp === 'number' ? exp : null;
  } catch {
    return null;
  }
}

function signatureOk(alg, header, signingInput, sig, { jwtSecret, jwks }) {
  if (alg === 'HS256') {
    if (typeof jwtSecret !== 'string' || jwtSecret.length < 32) return false;
    const expected = createHmac('sha256', jwtSecret).update(signingInput).digest();
    return sig.length === expected.length && timingSafeEqual(sig, expected);
  }
  if (alg !== 'ES256' && alg !== 'RS256') return false;          // never 'none', never anything else
  const jwk = (jwks ?? []).find((k) => k.kid === header.kid && (!k.alg || k.alg === alg));
  if (!jwk || (alg === 'ES256' && jwk.kty !== 'EC') || (alg === 'RS256' && jwk.kty !== 'RSA')) return false;
  const key = createPublicKey({ key: jwk, format: 'jwk' });
  return alg === 'ES256'
    ? cryptoVerify('sha256', Buffer.from(signingInput), { key, dsaEncoding: 'ieee-p1363' }, sig)
    : cryptoVerify('sha256', Buffer.from(signingInput), key, sig);
}

/**
 * Verified tenant claims, or null.
 * opts: { jwtSecret?, jwks?: JWK[], issuer?: string, allowDevIssuer?: boolean, now?: seconds }
 */
export function verifyAccessToken(token, opts = {}) {
  const parts = typeof token === 'string' ? token.split('.') : [];
  if (parts.length !== 3) return null;
  try {
    const header = decodePart(parts[0]);
    const sig = Buffer.from(parts[2], 'base64url');
    if (!signatureOk(header.alg, header, `${parts[0]}.${parts[1]}`, sig, opts)) return null;
    const c = decodePart(parts[1]);
    const now = opts.now ?? Math.floor(Date.now() / 1000);
    if (typeof c.exp !== 'number' || c.exp <= now - CLOCK_SKEW_S) return null;
    if (typeof c.iat === 'number' && c.iat > now + CLOCK_SKEW_S) return null;
    if (c.role !== 'authenticated') return null;
    const aud = Array.isArray(c.aud) ? c.aud : [c.aud];
    if (!aud.includes('authenticated')) return null;
    if (c.iss === DEV_ISSUER) {
      if (!opts.allowDevIssuer) return null;
    } else if (c.iss === DEMO_ISSUER) {
      if (!opts.allowDemoIssuer) return null;
    } else if (opts.issuer && c.iss !== opts.issuer) {
      return null;
    }
    if (typeof c.sub !== 'string' || !UUID_RE.test(c.sub)) return null;
    const session = c.session_family === undefined ? {} : (typeof c.session_family === 'string' && UUID_RE.test(c.session_family) ? { session_family: c.session_family } : null);
    if (!session) return null;
    if (c.kimia_team === true) {
      if (c.seller_id !== undefined || c.seller_role !== undefined) return null;
      return { sub: c.sub, role: 'authenticated', seller_id: '', kimia_team: true, ...session, exp: c.exp, iat: c.iat };
    }
    if (typeof c.seller_id !== 'string' || !UUID_RE.test(c.seller_id)) return null;
    if (c.seller_role !== undefined && c.seller_role !== 'owner' && c.seller_role !== 'staff' && c.seller_role !== 'support') return null;
    return {
      sub: c.sub, role: 'authenticated', seller_id: c.seller_id,
      ...(c.seller_role ? { seller_role: c.seller_role } : {}),
      ...session, exp: c.exp, iat: c.iat,
    };
  } catch {
    return null;
  }
}
