import { verifyOptOutToken } from '@/lib/opt-out-token.mjs';
import { withPublicActions } from '@/lib/db';

export const dynamic = 'force-dynamic';

function secret() {
  const s = process.env.OPT_OUT_SECRET;
  if (!s) throw new Error('OPT_OUT_SECRET is not configured');
  return s;
}

async function optOut(formData: FormData) {
  'use server';
  const { redirect } = await import('next/navigation');
  const token = String(formData.get('token') ?? '');
  const logId = verifyOptOutToken(token, secret());
  if (!logId) redirect(`/u/${encodeURIComponent(token)}?state=invalid`);
  await withPublicActions((db) => db.query('SELECT public.opt_out_by_log($1)', [logId]));
  redirect(`/u/${encodeURIComponent(token)}?state=done`);
}

// Opening the link never unsubscribes by itself (link scanners and previews
// fetch URLs); the customer confirms with one button press (POST).
export default async function OptOutPage({ params, searchParams }: {
  params: Promise<{ token: string }>;
  searchParams: Promise<{ state?: string }>;
}) {
  const { token } = await params;
  const { state } = await searchParams;
  const valid = verifyOptOutToken(token, secret()) !== null;
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>لغو دریافت پیام‌های تبلیغاتی</h1>
          {!valid || state === 'invalid' ? (
            <p className="notice">این پیوند معتبر نیست یا ناقص کپی شده است.</p>
          ) : state === 'done' ? (
            <p className="notice">انجام شد. از این فروشگاه دیگر پیام تبلیغاتی دریافت نمی‌کنید و پیام‌های در صف هم لغو شدند.</p>
          ) : (
            <form action={optOut}>
              <p className="muted">با تأیید، دریافت همه پیام‌های تبلیغاتی این فروشگاه برای شما فوراً متوقف می‌شود.</p>
              <input type="hidden" name="token" value={token} />
              <button className="btn btn-primary" type="submit">لغو دریافت پیام</button>
            </form>
          )}
        </div>
      </div>
    </main>
  );
}
