import { NextResponse, type NextRequest } from 'next/server';
import { SESSION_COOKIE, signJwt } from '@/lib/auth';
import { claimsFromAccessTokenHook } from '@/lib/db';
import { DEV_ACCOUNTS } from '@/lib/dev-accounts';

// Development stand-in for Supabase Auth. The client only picks a demo USER;
// the tenant (seller_id) and role come from seller_members via the same
// custom_access_token_hook Supabase would call when minting a real token.
export async function POST(req: NextRequest) {
  if (process.env.NODE_ENV === 'production' || process.env.DEV_LOGIN_ENABLED !== 'true') {
    return NextResponse.json({ error: 'not found' }, { status: 404 });
  }
  const form = await req.formData();
  const account = String(form.get('account') ?? '');
  const entry = Object.prototype.hasOwnProperty.call(DEV_ACCOUNTS, account)
    ? DEV_ACCOUNTS[account as keyof typeof DEV_ACCOUNTS]
    : null;
  if (!entry) return NextResponse.json({ error: 'unknown demo account' }, { status: 400 });

  const claims = await claimsFromAccessTokenHook(entry.userId);
  if (typeof claims.seller_id !== 'string') {
    return NextResponse.json({ error: 'this user has no active seller membership' }, { status: 403 });
  }
  const role = claims.seller_role === 'owner' || claims.seller_role === 'staff' ? claims.seller_role : undefined;
  const token = signJwt({ sub: entry.userId, role: 'authenticated', seller_id: claims.seller_id, seller_role: role });
  const res = NextResponse.redirect(new URL('/', req.url), 303);
  res.cookies.set(SESSION_COOKIE, token, { httpOnly: true, sameSite: 'lax', secure: false, path: '/', maxAge: 8 * 3600 });
  return res;
}
