import { NextResponse, type NextRequest } from 'next/server';
import { authProvider } from '@/lib/local-auth.mjs';
import { refreshLocal } from '@/lib/local-session';

export const dynamic = 'force-dynamic';

/**
 * POST /api/auth/refresh — the local login's token endpoint (0115), called by the middleware, which cannot reach
 * the database itself. The refresh token is the credential (32 random bytes, single use, rotated); a reused one
 * ends its whole session. 404 unless AUTH_PROVIDER=local.
 */
export async function POST(req: NextRequest) {
  const headers = { 'cache-control': 'no-store' };
  if (authProvider() !== 'local') return NextResponse.json({ error: 'not found' }, { status: 404, headers });
  const body = await req.json().catch(() => null) as { refresh_token?: unknown } | null;
  const token = typeof body?.refresh_token === 'string' && /^[A-Za-z0-9_-]{43}$/.test(body.refresh_token) ? body.refresh_token : null;
  if (!token) return NextResponse.json({ error: 'invalid' }, { status: 400, headers });
  const s = await refreshLocal(token).catch(() => null);
  // another request of the same browser rotated it a moment ago: keep the cookies, that response carries the new ones
  if (s === 'busy') return NextResponse.json({ error: 'busy' }, { status: 409, headers });
  if (!s) return NextResponse.json({ error: 'invalid' }, { status: 401, headers });
  return NextResponse.json({ access_token: s.accessToken, refresh_token: s.refreshToken, expires_in: s.expiresIn }, { headers });
}
