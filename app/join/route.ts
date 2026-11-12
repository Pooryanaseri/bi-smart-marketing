import { NextResponse, type NextRequest } from 'next/server';

// «ساخته‌شده با …» and a store's own invitation (migration 0138): remember where the visitor came from (a store's code
// or the public page they were on) for 30 days, then the signup. Nothing is recorded until a store is created.
const REF_COOKIE = 'bi_ref';
const KIND = /^[sgipmfw]$/;   // w: a success card (0197)
const CODE = /^[0-9A-Za-z]{10}$/;

export function GET(req: NextRequest) {
  const k = req.nextUrl.searchParams.get('k') ?? '', c = req.nextUrl.searchParams.get('c') ?? '';
  const res = NextResponse.redirect(new URL('/signup', req.nextUrl.origin), { status: 302, headers: { 'cache-control': 'no-store' } });
  if (KIND.test(k) && CODE.test(c)) {
    res.cookies.set(REF_COOKIE, `${k}:${c}`, { httpOnly: true, sameSite: 'lax', secure: process.env.NODE_ENV === 'production', path: '/', maxAge: 30 * 86400 });
  }
  return res;
}
