import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { mayPrepare } from '@/modules/team';
import { withTenant } from '@/lib/db';
import { faDec, faInt } from '@/lib/format';
import { getTaxLines, getTaxProfile, monthRange, productsMissingSstid } from '@/modules/tax';
import { productTaxAction, taxProfileAction } from '../actions';

export const dynamic = 'force-dynamic';

const MONTHS = ['فروردین', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر', 'آبان', 'آذر', 'دی', 'بهمن', 'اسفند'];

/** Moadian readiness (0118): what a filing of this month needs, what is missing, and the file for the accountant. */
export default async function TaxPage({ searchParams }: { searchParams: Promise<{ y?: string; m?: string }> }) {
  const claims = await getSessionClaims('/tax');
  if (!claims) redirect('/');
  // 0188: the supporter reads it too; the store's tax details stay the owner's to change, product ids the preparer's
  if (!seesOwnerViews(claims)) redirect('/');
  const owner = claims.seller_role === 'owner';
  const q = await searchParams;
  const r = monthRange(Number(q.y) || undefined, Number(q.m) || undefined);
  const { profile, lines, missing, prep } = await withTenant(claims, async (db) => ({
    prep: await mayPrepare(db, claims.seller_role),
    profile: await getTaxProfile(db), lines: await getTaxLines(db, r.from, r.to), missing: await productsMissingSstid(db, r.from, r.to),
  }));
  const invoices = new Set(lines.map((l) => l.invoice_id)).size;
  const typed1 = new Set(lines.filter((l) => l.buyer_type === 1).map((l) => l.invoice_id)).size;
  const incomplete = new Set(lines.filter((l) => l.missing.length > 0).map((l) => l.invoice_id)).size;
  const profileOk = !!(profile?.economic_code && profile.memory_id);
  const self = `/tax?y=${r.y}&m=${r.m}`;

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>آمادگی سامانه مودیان</h1><div className="muted">اطلاعاتی که فاکتورهای فروش برای ثبت در سامانه مودیان لازم دارند</div></div>
        <div className="topbar-actions"><Link href="/accounting" className="btn">حسابداری</Link></div>
      </header>

      <p className="notice">
        این اپ فاکتورها را خودش به سامانه مودیان نمی‌فرستد. فرستادن، گواهی امضای خود فروشگاه یا قرارداد با یک «شرکت معتمد» را لازم دارد.
        این صفحه اطلاعات لازم را کامل و یک‌جا می‌کند تا حسابدار یا شرکت معتمد ثبت کند. مهلت‌ها و الزام‌ها را با حسابدارتان بررسی کنید.
      </p>

      <section className="section" aria-labelledby="profile-h">
        <div className="section-head"><h2 id="profile-h">اطلاعات مالیاتی فروشگاه</h2><span className={`badge ${profileOk ? 'success' : 'warning'}`}>{profileOk ? 'کامل' : 'ناقص'}</span></div>
        <div className="card"><div className="card-body">
          {!owner && <p className="muted" style={{ marginBlockStart: 0 }}>این اطلاعات را فقط مالک فروشگاه تغییر می‌دهد.</p>}
          <form action={taxProfileAction} className="sell-form">
            <input type="hidden" name="back" value={self} />
            <label>کد اقتصادی<input name="economic_code" defaultValue={profile?.economic_code ?? ''} inputMode="numeric" dir="ltr" disabled={!owner} /></label>
            <label>شناسه ملی (حقوقی) یا کد ملی (حقیقی)<input name="national_id" defaultValue={profile?.national_id ?? ''} inputMode="numeric" dir="ltr" disabled={!owner} /></label>
            <label>شناسه یکتای حافظه مالیاتی (۶ نویسه، از کارپوشه سامانه مودیان)<input name="memory_id" defaultValue={profile?.memory_id ?? ''} maxLength={6} dir="ltr" disabled={!owner} /></label>
            <label>نرخ مالیات بر ارزش افزوده (درصد)<input name="vat_rate" defaultValue={String(profile?.vat_rate ?? 10)} inputMode="decimal" dir="ltr" disabled={!owner} /></label>
            {owner && <button type="submit" className="btn btn-primary">ذخیره</button>}
          </form>
        </div></div>
      </section>

      <section className="section" aria-labelledby="month-h">
        <div className="section-head"><h2 id="month-h">فاکتورهای {MONTHS[r.m - 1]} {faInt(r.y).replace(/٬/g, '')}</h2>
          <form className="inline-form" method="get">
            <select name="m" defaultValue={r.m} aria-label="ماه">{MONTHS.map((n, i) => <option key={n} value={i + 1}>{n}</option>)}</select>
            <input name="y" defaultValue={r.y} inputMode="numeric" aria-label="سال" style={{ inlineSize: 80, flex: 'none' }} dir="ltr" />
            <button type="submit" className="btn">نمایش</button>
          </form>
        </div>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <p style={{ margin: 0 }}>{faInt(invoices)} فاکتور معتبر ({faInt(typed1)} با خریدار شناخته‌شده، نوع اول؛ بقیه نوع دوم). فاکتورهای لغوشده و نامعتبر در این فهرست نیستند.</p>
          {incomplete > 0
            ? <p className="notice danger-notice" style={{ margin: 0 }}>{faInt(incomplete)} فاکتور اطلاعات ناقص دارد: شناسه کالا/خدمت ۱۳ رقمی برای کالاهای پایین ثبت نشده است.</p>
            : invoices > 0 && <p className="notice" style={{ margin: 0 }}>همه ردیف‌ها شناسه کالا و نرخ مالیات دارند.</p>}
          {invoices > 0 && <p style={{ margin: 0 }}><a className="btn" href={`/api/tax/export?from=${r.from}&to=${r.to}`}>دریافت فایل اکسل برای حسابدار</a></p>}
          <p className="muted" style={{ margin: 0 }}>
            مالیات هر فاکتور همان است که هنگام فروش ثبت شده (ستون «مالیات ثبت‌شده»)؛ این صفحه مالیاتی حساب یا اضافه نمی‌کند.
            کد ملی یا اقتصادی خریدار را از صفحه هر مشتری ثبت کنید.
          </p>
        </div></div>
      </section>

      {missing.length > 0 && (
        <section className="section" aria-labelledby="sstid-h">
          <div className="section-head"><h2 id="sstid-h">کالاهای بدون شناسه کالا/خدمت</h2><span className="muted">{faInt(missing.length)} کالا</span></div>
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">کالا</th><th scope="col">ردیف فروش در این ماه</th><th scope="col">شناسه ۱۳ رقمی و نرخ (اختیاری)</th></tr></thead>
            <tbody>{missing.map((p) => (
              <tr key={p.id}>
                <td>{p.name}</td><td>{faInt(p.lines)}</td>
                <td>
                  {!prep ? <span className="muted">با اجازه مالک ثبت می‌شود</span> : (
                  <form action={productTaxAction} className="inline-form">
                    <input type="hidden" name="productId" value={p.id} /><input type="hidden" name="back" value={self} />
                    <input name="sstid" required inputMode="numeric" maxLength={13} placeholder="۱۳ رقم" aria-label={`شناسه کالا ${p.name}`} dir="ltr" style={{ inlineSize: 150, flex: 'none' }} />
                    <input name="vat_rate" inputMode="decimal" placeholder={profile ? faDec(profile.vat_rate) : '۱۰'} aria-label="نرخ ویژه این کالا (درصد)" title="نرخ ویژه این کالا (درصد)؛ خالی = نرخ فروشگاه" dir="ltr" style={{ inlineSize: 64, flex: 'none' }} />
                    <button type="submit" className="btn">ثبت</button>
                  </form>
                  )}
                </td>
              </tr>
            ))}</tbody>
          </table></div></div>
          <p className="muted">شناسه کالا/خدمت را از سامانه جامع تجارت یا فهرست شناسه‌های عمومی سامانه مودیان پیدا کنید.</p>
        </section>
      )}
    </main>
  );
}
