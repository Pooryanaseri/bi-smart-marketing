import { randomUUID } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { SESSION_COOKIE, signJwt } from '@/lib/auth';
import { DEV_SELLERS } from '@/lib/dev-sellers';

// Development stand-in for a real auth server (e.g. Supabase Auth + a custom
// access-token hook). The client only chooses a demo ACCOUNT; the seller_id
// placed in the signed JWT comes from the server-side DEV_SELLERS map.
export async function POST(req: NextRequest) {
  if (process.env.NODE_ENV === 'production' || process.env.DEV_LOGIN_ENABLED !== 'true') {
    return NextResponse.json({ error: 'not found' }, { status: 404 });
  }
  const form = await req.formData();
  const account = String(form.get('account') ?? '');
  const entry = Object.prototype.hasOwnProperty.call(DEV_SELLERS, account)
    ? DEV_SELLERS[account as keyof typeof DEV_SELLERS]
    : null;
  if (!entry) return NextResponse.json({ error: 'unknown demo account' }, { status: 400 });

  const token = signJwt({ sub: randomUUID(), role: 'authenticated', seller_id: entry.sellerId, seller_role: 'owner' });
  const res = NextResponse.redirect(new URL('/', req.url), 303);
  res.cookies.set(SESSION_COOKIE, token, { httpOnly: true, sameSite: 'lax', secure: false, path: '/', maxAge: 8 * 3600 });
  return res;
}
