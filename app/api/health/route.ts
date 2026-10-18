import { NextResponse } from 'next/server';
import { pingDatabase } from '@/lib/db';

export const dynamic = 'force-dynamic';

/** GET /api/health — liveness for an uptime monitor: the app answers and the database answers. No data. */
export async function GET() {
  const t0 = Date.now();
  try {
    await pingDatabase();
    return NextResponse.json({ ok: true, db: true, ms: Date.now() - t0 }, { headers: { 'cache-control': 'no-store' } });
  } catch {
    return NextResponse.json({ ok: false, db: false }, { status: 503, headers: { 'cache-control': 'no-store' } });
  }
}
