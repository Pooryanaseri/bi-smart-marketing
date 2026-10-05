import { timingSafeEqual } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { withPublicActions } from '@/lib/db';

// Delivery receipts from the SMS provider.
// POST { "provider": "kavenegar", "messageId": "123", "delivered": true, "at": "ISO"? }
// Header x-webhook-secret must equal SMS_WEBHOOK_SECRET. Duplicate or late
// receipts are no-ops in SQL (record_delivery_status), so retries are safe.
function authorized(req: NextRequest): boolean {
  const expected = process.env.SMS_WEBHOOK_SECRET;
  const given = req.headers.get('x-webhook-secret');
  if (!expected || expected.length < 32 || !given) return false;
  const a = Buffer.from(given);
  const b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

export async function POST(req: NextRequest) {
  if (!process.env.SMS_WEBHOOK_SECRET) return NextResponse.json({ error: 'webhook disabled' }, { status: 503 });
  if (!authorized(req)) return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  const body = await req.json().catch(() => null);
  const provider = typeof body?.provider === 'string' ? body.provider : null;
  const messageId = typeof body?.messageId === 'string' ? body.messageId : null;
  const at = typeof body?.at === 'string' && !Number.isNaN(Date.parse(body.at)) ? body.at : new Date().toISOString();
  if (!provider || !messageId || typeof body?.delivered !== 'boolean') {
    return NextResponse.json({ error: 'expected { provider, messageId, delivered }' }, { status: 400 });
  }
  const { rows } = await withPublicActions((db) =>
    db.query('SELECT public.record_delivery_status($1, $2, $3, $4::timestamptz) AS s', [provider, messageId, body.delivered, at])
  );
  return NextResponse.json({ status: rows[0].s });
}
