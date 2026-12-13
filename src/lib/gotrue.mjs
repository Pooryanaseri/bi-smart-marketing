// Minimal Supabase Auth (GoTrue) client over fetch — no SDK, no node: imports,
// so it also runs in Next.js middleware. Only the calls the app needs:
//   sendCode      POST /auth/v1/otp     email one-time code; never creates users
//   verifyCode    POST /auth/v1/verify  code -> session
//   refresh       POST /auth/v1/token?grant_type=refresh_token
//   logout        POST /auth/v1/logout  revokes the refresh token server-side
//   jwks          GET  /auth/v1/.well-known/jwks.json (public keys, cached)

const JWKS_TTL_MS = 10 * 60 * 1000;
// an unknown kid (key rotation) may force a refetch, but at most this often,
// so forged tokens with random kids cannot turn into a request flood
const JWKS_MIN_REFETCH_MS = 30 * 1000;
const jwksCache = new Map();

export function authConfigFromEnv(env = process.env) {
  const url = env.SUPABASE_URL?.trim().replace(/\/+$/, '');
  const anonKey = env.SUPABASE_ANON_KEY?.trim();
  return url && anonKey ? { url, anonKey, issuer: `${url}/auth/v1` } : null;
}

async function call(cfg, path, { method = 'POST', body, bearer } = {}) {
  const res = await fetch(`${cfg.url}/auth/v1${path}`, {
    method,
    headers: {
      apikey: cfg.anonKey,
      'content-type': 'application/json',
      ...(bearer ? { authorization: `Bearer ${bearer}` } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
    cache: 'no-store',
  });
  let data = null;
  try {
    data = await res.json();
  } catch {
    data = null;
  }
  return { ok: res.ok, status: res.status, data };
}

function session(r) {
  if (!r.ok || typeof r.data?.access_token !== 'string' || typeof r.data?.refresh_token !== 'string') {
    return { ok: false, status: r.status, error: r.data?.error_code ?? r.data?.error ?? r.data?.msg ?? 'auth_error' };
  }
  return {
    ok: true,
    accessToken: r.data.access_token,
    refreshToken: r.data.refresh_token,
    expiresIn: Number(r.data.expires_in) || 3600,
  };
}

/** Sends a one-time code to an existing user. Unknown emails get the same answer (no account probing). */
export async function sendCode(cfg, email) {
  const r = await call(cfg, '/otp', { body: { ...(email.startsWith('+98') ? {phone:email} : {email}), create_user: false } });
  return { ok: r.ok || r.status === 422 || r.status === 400, status: r.status, rateLimited: r.status === 429 };
}

export async function verifyCode(cfg, email, code) {
  return session(await call(cfg, '/verify', { body: email.startsWith('+98') ? { type: 'sms', phone:email, token:code } : { type: 'email', email, token: code } }));
}

export async function refresh(cfg, refreshToken) {
  return session(await call(cfg, '/token?grant_type=refresh_token', { body: { refresh_token: refreshToken } }));
}

export async function logout(cfg, accessToken) {
  const r = await call(cfg, '/logout', { bearer: accessToken });
  return { ok: r.ok || r.status === 401 || r.status === 403 || r.status === 404 };
}

/** Public signing keys; cached for 10 minutes, refetched early (rate-limited) when a kid is unknown. */
export async function jwks(cfg, { forKid } = {}) {
  const hit = jwksCache.get(cfg.url);
  const fresh = hit && Date.now() - hit.at < JWKS_TTL_MS;
  if (fresh && (!forKid || hit.keys.some((k) => k.kid === forKid))) return hit.keys;
  if (hit && Date.now() - hit.at < JWKS_MIN_REFETCH_MS) return hit.keys;
  const r = await call(cfg, '/.well-known/jwks.json', { method: 'GET' });
  const keys = Array.isArray(r.data?.keys) ? r.data.keys : [];
  jwksCache.set(cfg.url, { at: Date.now(), keys });
  return keys;
}
