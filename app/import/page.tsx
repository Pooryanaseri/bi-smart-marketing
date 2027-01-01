import { Opened } from '../service-review/opened';
import { mayPrepare } from '@/modules/team';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDateTime, faInt } from '@/lib/format';

const daysAgo = (t: string | null) => (t ? Math.floor((Date.now() - Date.parse(t)) / 86_400_000) : null);
import { getBatchIssues, getDataFreshness, getDataQuality, getRecentBatches, ISSUE_LABEL, KIND_LABEL, type ImportIssue } from '@/modules/ingestion';
import { ImportWizard } from './wizard';
import { SalesFileWizard } from './sales-wizard';
import { BooksFileWizard } from './books-wizard';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const ERRORS: Record<string, string> = {
  input: 'نوع داده و فایل را انتخاب کنید.',
  size: 'فایل خالی است یا از ۲ مگابایت بزرگ‌تر است.',
  parse: 'فایل CSV خوانا نیست (مثلاً یک گیومه باز مانده) یا بیش از ۵۰۰۰ ردیف دارد.',
  empty: 'فایل ردیف داده‌ای ندارد.',
};

export default async function ImportPage({ searchParams }: { searchParams: Promise<{ journey?:string; batch?: string; error?: string; reused?: string }> }) {
  const claims = await getSessionClaims('/import');
  if (!claims) redirect('/');
  const { journey:fromJourney, batch, error, reused } = await searchParams;
  const isOwner = claims.seller_role === 'owner';
  const prep = await withTenant(claims, (db) => mayPrepare(db, claims.seller_role));   // 0186: the supporter imports too (not the books)
  const selected = batch && UUID_RE.test(batch) ? batch : null;
  const data = await withTenant(claims, async (db) => ({
    batches: await getRecentBatches(db),
    issues: selected ? await getBatchIssues(db, selected) : [],
    quality: await getDataQuality(db), fresh: await getDataFreshness(db),
  }));
  const current = data.batches.find((b) => b.id === selected) ?? null;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>ورود داده</h1>
          <div className="muted">مشتریان، کالاها و فاکتورها از فایل CSV · هر ردیف بررسی و خطاها جدا گزارش می‌شوند</div>
        </div>
        <Link href="/" className="btn">بازگشت به صفحه اصلی</Link>
      </header>

      {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}

      {prep && (
        <section className="section" aria-labelledby="salesfile-h">
          <div className="section-head"><h2 id="salesfile-h">فایل فروش از نرم‌افزار حسابداری</h2><span className="muted">ساده‌ترین راه شروع</span></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <p style={{ margin: 0 }}>
              گزارش «فروش کالا به تفکیک فاکتور» یا هر فهرست فروش را از نرم‌افزار حسابداری‌تان (حسابفا، سپیدار، هلو، محک، همکاران…) یا اکسل خودتان بگیرید
              و همین‌جا بدهید. ستون‌ها از نامشان پیدا می‌شوند، تاریخ شمسی و ارقام فارسی خوانده می‌شود و کالاها، مشتریان و فاکتورها یک‌جا ساخته می‌شوند.
              سطرهای جمع و برگشت از فروش کنار گذاشته و شمرده می‌شوند.
            </p>
            <SalesFileWizard />
          </div></div>
        </section>
      )}

      {isOwner && (
        <section className="section" aria-labelledby="booksfile-h">
          <div className="section-head"><h2 id="booksfile-h">فایل خرید و هزینه از نرم‌افزار حسابداری</h2><span className="muted">سود دقیق، نه تخمینی</span></div>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <p style={{ margin: 0 }}>
              گزارش «خرید کالا به تفکیک فاکتور» یا فهرست هزینه‌ها (اجاره، حقوق، قبض، تبلیغات…) را از همان نرم‌افزار بدهید. خریدها قیمت خرید واقعی کالا
              (میانگین) و موجودی انبار را درست می‌کنند؛ هزینه‌ها هزینه ثابت ماه را برای «هدف امروز» و سود و زیان می‌سازند. همه در دفاتر حسابداری اپ
              ثبت می‌شود و ورود دوباره همان فایل چیزی را دو بار ثبت نمی‌کند.
            </p>
            <BooksFileWizard />
          </div></div>
        </section>
      )}

      <section className="section">
        <div className="card"><div className="card-body">
          {prep ? (
            <ImportWizard issueLabel={ISSUE_LABEL} />
          ) : (
            <p className="notice">فقط مالک فروشگاه می‌تواند داده وارد کند. شما نتیجه ورودهای قبلی را می‌بینید.</p>
          )}
          <p className="muted" style={{ marginBlockStart: 12 }}>
            نمونه فایل:{' '}
            {(['customers', 'products', 'invoices'] as const).map((k, n) => (
              <span key={k}>{n > 0 && ' · '}<a href={`/import/template/${k}`} download>{KIND_LABEL[k]}</a></span>
            ))}.
            ستون‌ها انگلیسی یا فارسی (مثل «شماره فاکتور»، «کد کالا») پذیرفته می‌شوند. ارقام فارسی، شماره موبایل با هر قالب، و مبالغ ریالی (ستون «واحد پول») یکسان‌سازی می‌شوند.
            زمانِ بدون منطقه زمانی به وقت تهران خوانده می‌شود. ورود دوباره همان فایل کاری انجام نمی‌دهد.
          </p>
        </div></div>
      </section>

      {current?.summary && (
        <section className="section" aria-labelledby="result-h">
          <div className="section-head">
            <h2 id="result-h">نتیجه ورود {KIND_LABEL[current.kind]}</h2>
            <span className={`badge ${current.summary.rejected ? 'warning' : 'success'}`}>
              {current.summary.rejected ? `${faInt(current.summary.rejected)} ردیف رد شد` : 'همه ردیف‌ها پذیرفته شد'}
            </span>
          </div>
          {reused && <p className="notice" role="status">این فایل قبلاً وارد شده بود؛ چیزی تغییر نکرد و نتیجه قبلی نمایش داده می‌شود.</p>}
          <div className="import-stats">
            <Stat label="ردیف‌ها" value={current.summary.rows} />
            <Stat label="جدید" value={current.summary.inserted} />
            <Stat label="به‌روزشده" value={current.summary.updated} />
            <Stat label="نادیده" value={current.summary.skipped} />
            <Stat label="رد شده" value={current.summary.rejected} />
            <Stat label="هشدار" value={current.summary.warnings} />
          </div>
          {data.issues.length > 0 && <IssueTable issues={data.issues} />}
        </section>
      )}

      <section className="section" aria-labelledby="health-h">
        <div className="section-head"><h2 id="health-h">سلامت داده</h2>{fromJourney==='1'&&<Opened path="partial"/>}<span className="muted">تحلیل‌ها فقط به اندازه داده‌ها درست‌اند</span></div>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>مورد</th><th>وضعیت</th><th>یعنی چه</th></tr></thead>
          <tbody>
            {([
              ['آخرین فاکتور', data.fresh.last_invoice, 3, 'اگر فروش ثبت نشود، بخش‌بندی مشتری و پیشنهادها کهنه می‌شوند.'],
              ['آخرین ورود داده', data.fresh.last_import, 7, 'ورود منظم (مثلاً روزانه) داده‌ها را تازه نگه می‌دارد.'],
              ['آخرین محاسبه شبانه', data.fresh.last_analytics, 2, 'بخش‌بندی و عددهای مهم هر شب دوباره محاسبه می‌شوند.'],
              ['آخرین پیش‌بینی فروش', data.fresh.last_forecast, 8, 'پیش‌بینی هفتگی ساخته می‌شود.'],
              ['آخرین امتیازدهی مدل‌ها', data.fresh.last_model_score, 8, 'مدل‌ها هفتگی امتیاز می‌دهند.'],
            ] as const).map(([label, t, max, why]) => {
              const d = daysAgo(t);
              return (
                <tr key={label}><td>{label}</td>
                  <td>{t == null ? <span className="badge warning">هرگز</span> : <span className={`badge ${d! > max ? 'warning' : 'success'}`}>{faDateTime(t)}{d! > max ? ` · ${faInt(d)} روز پیش` : ''}</span>}</td>
                  <td className="wrap muted">{why}</td></tr>
              );
            })}
            <tr><td>کالای بدون بهای تمام‌شده</td><td>{faInt(data.quality.products_without_cost)}</td><td className="wrap muted">بدون بها، سود خالص و تصمیم تخفیف ممکن نیست.</td></tr>
            <tr><td>کالا با حاشیه منفی</td><td>{faInt(data.quality.products_negative_margin)}</td><td className="wrap muted">قیمت فروش کمتر از بها؛ درستی قیمت‌ها را بررسی کنید.</td></tr>
            <tr><td>فاکتور با جمع ناهمخوان</td><td>{faInt(data.quality.invoices_total_mismatch)}</td><td className="wrap muted">جمع اقلام با مبلغ فاکتور یکی نیست.</td></tr>
            <tr><td>فاکتور بدون قلم کالا</td><td>{faInt(data.quality.invoices_without_items)}</td><td className="wrap muted">برای سبد خرید و پیشنهاد کالا قابل استفاده نیست.</td></tr>
            <tr><td>مشتری بدون راه تماس</td><td>{faInt(data.quality.customers_without_contact)}</td><td className="wrap muted">بدون موبایل یا ایمیل، پیامی نمی‌گیرد.</td></tr>
          </tbody>
        </table></div></div>
      </section>

      <section className="section" aria-labelledby="hist-h">
        <div className="section-head"><h2 id="hist-h">ورودهای اخیر</h2></div>
        <div className="card">
          {data.batches.length === 0 ? (
            <div className="empty">هنوز داده‌ای وارد نشده است.</div>
          ) : (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th>زمان</th><th>نوع</th><th className="num">ردیف</th><th className="num">رد شده</th><th className="num">هشدار</th><th /></tr></thead>
              <tbody>
                {data.batches.map((b) => (
                  <tr key={b.id}>
                    <td>{faDateTime(b.finishedAt ?? b.startedAt)}</td>
                    <td>{KIND_LABEL[b.kind]}</td>
                    <td className="num">{faInt(b.summary?.rows ?? 0)}</td>
                    <td className="num">{faInt(b.summary?.rejected ?? 0)}</td>
                    <td className="num">{faInt(b.summary?.warnings ?? 0)}</td>
                    <td><FilterLink href={`/import?batch=${b.id}`}>جزئیات</FilterLink></td>
                  </tr>
                ))}
              </tbody>
            </table></div>
          )}
        </div>
      </section>
    </main>
  );
}

function Stat({ label, value }: { label: string; value: number }) {
  return (
    <div className="kpi"><div className="kpi-label">{label}</div><div className="kpi-value">{faInt(value)}</div></div>
  );
}

function IssueTable({ issues }: { issues: ImportIssue[] }) {
  return (
    <div className="card" style={{ marginBlockStart: 12 }}>
      <div className="table-wrap"><table className="table-stack">
        <thead><tr><th className="num">ردیف</th><th>کلید</th><th>نوع</th><th>توضیح</th><th>مقدار</th></tr></thead>
        <tbody>
          {issues.map((i, n) => (
            <tr key={n}>
              <td className="num">{faInt(i.rowNumber)}</td>
              <td><bdi dir="ltr">{i.recordKey ?? '—'}</bdi></td>
              <td><span className={`badge ${i.severity === 'error' ? 'danger' : 'warning'}`}>{i.severity === 'error' ? 'رد شد' : 'هشدار'}</span></td>
              <td className="wrap">{ISSUE_LABEL[i.code] ?? i.code}</td>
              <td><bdi dir="ltr">{i.value ?? ''}</bdi></td>
            </tr>
          ))}
        </tbody>
      </table></div>
    </div>
  );
}
