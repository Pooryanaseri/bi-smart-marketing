// A small stand-in for Supabase Auth (GoTrue) used by tests. It mimics the
// endpoints and response shapes the app calls, signs ES256 tokens, and — like
// Supabase — passes every token through the REAL public.custom_access_token_hook
// in our database (as supabase_auth_admin), so seller_id / seller_role come from
// seller_members exactly as in production.
import http from 'node:http';
import { createSign, generateKeyPairSync, randomBytes, randomInt, randomUUID } from 'node:crypto';
import pg from 'pg';

const b64 = (v) => Buffer.from(v).toString('base64url');

export async function startMockGoTrue({ databaseUrl, users, anonKey = 'test-anon-key', ttlSeconds = 3600 }) {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const kid = 'test-key-' + randomBytes(3).toString('hex');
  const jwk = { ...publicKey.export({ format: 'jwk' }), kid, alg: 'ES256', use: 'sig' };
  const db = new pg.Client({ connectionString: databaseUrl });
  await db.connect();

  const codes = new Map();      // email -> { code, exp, sends: [ms] }
  const refreshTokens = new Map(); // token -> { userId, sessionId, used }
  const revokedSessions = new Set();
  const state = { lastCode: new Map(), ttlSeconds };
  let issuer = '';

  async function hookClaims(userId, claims) {
    await db.query('BEGIN');
    try {
      await db.query('SET LOCAL ROLE supabase_auth_admin');
      const { rows } = await db.query('SELECT public.custom_access_token_hook($1::jsonb) AS e',
        [JSON.stringify({ user_id: userId, claims })]);
      await db.query('COMMIT');
      return rows[0].e.claims;
    } catch (e) {
      await db.query('ROLLBACK');
      throw e;
    }
  }

  async function issue(userId, email, sessionId = randomUUID()) {
    const now = Math.floor(Date.now() / 1000);
    const base = { sub: userId, aud: 'authenticated', role: 'authenticated', email, iss: issuer,
      iat: now, exp: now + state.ttlSeconds, session_id: sessionId };
    const claims = await hookClaims(userId, base);
    const header = b64(JSON.stringify({ alg: 'ES256', typ: 'JWT', kid }));
    const payload = b64(JSON.stringify(claims));
    const sig = createSign('sha256').update(`${header}.${payload}`).sign({ key: privateKey, dsaEncoding: 'ieee-p1363' });
    const refresh = randomBytes(16).toString('hex');
    refreshTokens.set(refresh, { userId, email, sessionId, used: false });
    return { access_token: `${header}.${payload}.${b64(sig)}`, token_type: 'bearer', expires_in: state.ttlSeconds,
      expires_at: now + state.ttlSeconds, refresh_token: refresh, user: { id: userId, email } };
  }

  const send = (res, status, body) => {
    res.writeHead(status, { 'content-type': 'application/json' });
    res.end(body === undefined ? '' : JSON.stringify(body));
  };

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url, 'http://x');
      if (url.pathname === '/auth/v1/.well-known/jwks.json') return send(res, 200, { keys: [jwk] });
      if (req.headers.apikey !== anonKey) return send(res, 401, { msg: 'Invalid API key' });
      let body = '';
      for await (const chunk of req) body += chunk;
      const data = body ? JSON.parse(body) : {};

      if (url.pathname === '/auth/v1/otp') {
        const email = String(data.email ?? '').toLowerCase();
        if (!users[email]) return send(res, 422, { error_code: 'otp_disabled', msg: 'Signups not allowed for otp' });
        const entry = codes.get(email) ?? { sends: [] };
        entry.sends = entry.sends.filter((t) => Date.now() - t < 60_000);
        if (entry.sends.length >= 5) return send(res, 429, { error_code: 'over_email_send_rate_limit' });
        entry.code = String(randomInt(0, 1_000_000)).padStart(6, '0');
        entry.exp = Date.now() + 5 * 60_000;
        entry.sends.push(Date.now());
        codes.set(email, entry);
        state.lastCode.set(email, entry.code);
        return send(res, 200, {});
      }
      if (url.pathname === '/auth/v1/verify') {
        const email = String(data.email ?? '').toLowerCase();
        const entry = codes.get(email);
        if (data.type !== 'email' || !entry?.code || entry.code !== data.token || entry.exp < Date.now()) {
          return send(res, 403, { error_code: 'otp_expired', msg: 'Token has expired or is invalid' });
        }
        entry.code = null;                                    // single use
        return send(res, 200, await issue(users[email], email));
      }
      if (url.pathname === '/auth/v1/token' && url.searchParams.get('grant_type') === 'refresh_token') {
        const t = refreshTokens.get(data.refresh_token);
        if (!t || t.used || revokedSessions.has(t.sessionId)) {
          return send(res, 400, { error_code: 'refresh_token_not_found', msg: 'Invalid Refresh Token' });
        }
        t.used = true;                                        // rotation
        return send(res, 200, await issue(t.userId, t.email, t.sessionId));
      }
      if (url.pathname === '/auth/v1/logout') {
        const token = String(req.headers.authorization ?? '').replace(/^Bearer /, '');
        try {
          revokedSessions.add(JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString()).session_id);
        } catch {
          return send(res, 401, { msg: 'invalid JWT' });
        }
        return send(res, 204);
      }
      return send(res, 404, { msg: 'not found' });
    } catch (e) {
      return send(res, 500, { msg: e.message });
    }
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const url = `http://127.0.0.1:${server.address().port}`;
  issuer = `${url}/auth/v1`;
  return {
    url, anonKey, kid, jwk, state,
    config: { url, anonKey, issuer },
    close: async () => { await new Promise((r) => server.close(r)); await db.end(); },
  };
}
