import { NextResponse } from 'next/server';
import { pingDatabase } from '@/lib/db';

export const dynamic = 'force-dynamic';

// Open to an uptime monitor without login, so a flood must not take the pool's connections:
// one database ping per 5 seconds at most, shared by concurrent requests.
let last: { at: number; result: Promise<{ ok: boolean; ms: number }> } | null = null;

function ping(): Promise<{ ok: boolean; ms: number }> {
  const now = Date.now();
  if (!last || now - last.at > 5_000) {
    const t0 = now;
    last = { at: now, result: pingDatabase().then(() => ({ ok: true, ms: Date.now() - t0 }), () => ({ ok: false, ms: Date.now() - t0 })) };
  }
  return last.result;
}

/** GET /api/health — liveness for an uptime monitor: the app answers and the database answers. No data. */
export async function GET() {
  const r = await ping();
  return r.ok
    ? NextResponse.json({ ok: true, db: true, ms: r.ms }, { headers: { 'cache-control': 'no-store' } })
    : NextResponse.json({ ok: false, db: false }, { status: 503, headers: { 'cache-control': 'no-store' } });
}
