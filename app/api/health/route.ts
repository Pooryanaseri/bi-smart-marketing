import { NextResponse } from 'next/server';
import { pingDatabase, schedulerHeartbeat } from '@/lib/db';

export const dynamic = 'force-dynamic';

// Open to an uptime monitor without login, so a flood must not take the pool's connections:
// one database ping per 5 seconds at most, shared by concurrent requests.
type Ping = { ok: boolean; ms: number; worker?: { minutes_since: number | null; failing: string[]; stale_after?: number } };
let last: { at: number; result: Promise<Ping> } | null = null;

// once the built-in scheduler (npm run worker) has run, a worker silent for longer than this is an outage:
// it can no longer alert by itself, so the uptime monitor watching this endpoint does
const WORKER_STALE_MIN = 15;

function ping(): Promise<Ping> {
  const now = Date.now();
  if (!last || now - last.at > 5_000) {
    const t0 = now;
    last = { at: now, result: pingDatabase().then(
      async () => ({ ok: true, ms: Date.now() - t0, worker: await schedulerHeartbeat().catch(() => undefined) }),
      () => ({ ok: false, ms: Date.now() - t0 })) };
  }
  return last.result;
}

/**
 * GET /api/health — liveness for an uptime monitor: the app and the database answer, and the background worker
 * beats (when it has ever run). No data: counts, minutes and job names only.
 */
export async function GET() {
  const r = await ping();
  const headers = { 'cache-control': 'no-store' };
  if (!r.ok) return NextResponse.json({ ok: false, db: false }, { status: 503, headers });
  const m = r.worker?.minutes_since;
  // 0114: a worker started every few minutes by an outside timer stays ok for 3 of its intervals
  const workerOk = m != null && !r.worker?.failing.length && m <= Math.max(WORKER_STALE_MIN, Number(r.worker?.stale_after ?? 0));
  const readiness=m==null?'unknown':r.worker?.failing.length?'failing':workerOk?'current':'stale';
  const worker = r.worker ? { ok: workerOk, minutes_since: m, failing: r.worker.failing } : undefined;
  return NextResponse.json({ ok: workerOk, readiness, live:true, db: true, ms: r.ms, worker }, { status: readiness==='stale'||readiness==='failing'?503:200, headers });
}
