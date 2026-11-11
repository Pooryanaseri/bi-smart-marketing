import { NextResponse, type NextRequest } from 'next/server';
import { gatewayFromEnv } from '@/lib/billing.mjs';
import { withPublicActions } from '@/lib/db';

export const dynamic = 'force-dynamic';

/**
 * GET /billing/callback?Authority=…&Status=OK|NOK — the gateway sends the payer back here (0116). No session is
 * needed: the payment is found by its ticket, the amount comes from the database, and it counts only after the
 * gateway's own verify of that amount. Visiting this URL by hand changes nothing unless the gateway says paid.
 */
export async function GET(req: NextRequest) {
  const back = (q: string) => NextResponse.redirect(new URL(`/billing?pay=${q}`, process.env.APP_BASE_URL || req.url), 303);
  const authority = req.nextUrl.searchParams.get('Authority') ?? '';
  if (!/^[A-Za-z0-9_-]{8,64}$/.test(authority)) return back('unknown');
  const gw = gatewayFromEnv();
  const p = await withPublicActions(async (db) => (await db.query('SELECT * FROM public.billing_payment_by_authority($1)', [authority])).rows[0]);
  if (!p || !gw || p.gateway !== gw.name) return back('unknown');
  if (p.status !== 'pending') return back(p.status === 'paid' ? 'paid' : 'failed');
  const v = req.nextUrl.searchParams.get('Status') === 'OK' ? await gw.verify(authority, Number(p.amount_rial)) : { ok: false as const, error: 'cancelled' };
  if (!v.ok && v.error !== 'cancelled') console.error(`billing verify failed: ${v.error}`);
  // the gateway did not answer: the money may have moved; keep it pending, the payer reloads this page to ask again
  if (!v.ok && 'retry' in v && v.retry) return back(`check&a=${encodeURIComponent(authority)}`);
  const r = await withPublicActions(async (db) => (await db.query('SELECT public.billing_confirm($1, $2, $3) AS r',
    [authority, v.ok ? v.refId : null, v.ok])).rows[0].r);
  return back(r.status === 'paid' ? (r.kind === 'success_fee' ? 'fee_paid' : 'paid') : 'failed');
}
