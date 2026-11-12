import type { Metadata } from 'next';
import { withPublicActions } from '@/lib/db';
import { BRAND } from '@/lib/brand.mjs';
import { INDUSTRIES } from '@/lib/business-profile.mjs';
import { signupEnabled } from '@/lib/local-session';
import { isoToJalali } from '@/lib/jalali.mjs';
import { MONTHS_FA } from '@/lib/goal.mjs';

export const dynamic = 'force-dynamic';
export const metadata: Metadata = { robots: { index: false } };

// «کارنامه موفقیت» (migration 0197): a goal a store reached, shared by its owner — percentages only, the name only if
// the owner chose it, a snapshot that never changes, gone once revoked. Opening it records nothing.
const CODE = /^[0-9A-Za-z]{10}$/;
interface Card { horizon: number; start: string; end: string; achieved_pct: number; growth_pct: number | null; industry: string | null; store: string | null; code: string }

const faDate = (iso: string) => { const { jy, jm } = isoToJalali(iso); return `${MONTHS_FA[jm - 1]} ${new Intl.NumberFormat('fa-IR', { useGrouping: false }).format(jy)}`; };
const pct = (v: number) => `${new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 }).format(Math.abs(v))}٪`;
const SPAN: Record<number, string> = { 1: 'یک ماه', 3: 'سه ماه', 6: 'شش ماه', 12: 'یک سال' };

export default async function SuccessCardPage({ params }: { params: Promise<{ code: string }> }) {
  const { code } = await params;
  const c = CODE.test(code)
    ? await withPublicActions(async (db) => (await db.query<{ p: Card | null }>('SELECT public.success_card_page($1) AS p', [code])).rows[0].p)
    : null;
  const who = c ? (c.store ?? `یک فروشگاه ${c.industry && c.industry !== 'other' ? (INDUSTRIES as Record<string, string>)[c.industry] ?? '' : ''}`.trim()) : '';
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {!c ? <p className="notice">این صفحه وجود ندارد یا صاحبش آن را برداشته است.</p> : (
            <>
              <p className="muted" style={{ margin: 0 }}>کارنامه موفقیت · {BRAND.name}</p>
              <h1 style={{ margin: 0, fontSize: 22 }}>{who} به هدف سود {SPAN[c.horizon] ?? `${c.horizon} ماه`} خود رسید</h1>
              <div className="kpis goal-kpis">
                <div className="kpi success"><div className="kpi-label">رسیدن به هدف</div><div className="kpi-value">{pct(c.achieved_pct)}</div></div>
                {c.growth_pct != null && (
                  <div className="kpi primary"><div className="kpi-label">{c.growth_pct >= 0 ? 'رشد سود' : 'تغییر سود'} نسبت به روند خودش</div><div className="kpi-value">{c.growth_pct < 0 ? 'منفی ' : ''}{pct(c.growth_pct)}</div></div>
                )}
              </div>
              <p style={{ margin: 0 }}>دوره: {faDate(c.start)} تا {faDate(c.end)}.</p>
              <p className="muted" style={{ margin: 0 }}>
                سود خالص یعنی فروش منهای قیمت خرید و تخفیف، فقط از فاکتورهای معتبر. «روند» سود معمول همین مدت است که پیش از شروع دوره از روی فروش خود فروشگاه حساب شد.
                عددها همان روز ساخت این صفحه ثبت شده‌اند و بعد عوض نمی‌شوند. مبلغی نشان داده نمی‌شود.
              </p>
              {signupEnabled() && (
                <p style={{ margin: 0 }}>
                  <a className="btn btn-primary" href={`/join?k=w&c=${encodeURIComponent(c.code)}`}>برای فروشگاه شما هم: ۱۴ روز رایگان</a>
                </p>
              )}
            </>
          )}
        </div>
      </div>
    </main>
  );
}
