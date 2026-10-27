import Link from 'next/link';
import { faInt } from '@/lib/format';
import { DEV_ACCOUNTS } from '@/lib/dev-accounts';
import { authConfigFromEnv } from '@/lib/gotrue.mjs';
import type { DataQuality } from '@/modules/ingestion';

// Shared by the home page («امروز») and the store report (/report).

function devLoginEnabled() {
  return process.env.NODE_ENV !== 'production' && process.env.DEV_LOGIN_ENABLED === 'true';
}

export function SignedOut() {
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ورود</h1>
          <p className="muted">
            فروشگاه و نقش شما فقط از عضویت ثبت‌شده در سرور تعیین می‌شود، نه از انتخاب مرورگر. در محیط توسعه یکی از کاربران نمونه را انتخاب کنید.
          </p>
          {devLoginEnabled() ? (
            <form action="/api/dev-login" method="post">
              {Object.entries(DEV_ACCOUNTS).map(([key, a]) => (
                <button key={key} className="btn btn-primary" name="account" value={key} type="submit">
                  ورود به‌عنوان {a.label}
                </button>
              ))}
            </form>
          ) : authConfigFromEnv() ? null : (
            <p className="notice">ورود آزمایشی غیرفعال است. برای توسعه محلی DEV_LOGIN_ENABLED=true را تنظیم کنید.</p>
          )}
          {authConfigFromEnv() && <Link href="/login" className="btn btn-primary">ورود با ایمیل</Link>}
          <p className="muted" style={{ marginBlockEnd: 0 }}>هنوز حساب ندارید؟ <Link href="/scan">اسکن رایگان فروشتان (بدون ثبت‌نام)</Link></p>
        </div>
      </div>
    </main>
  );
}

export function AccessInactive() {
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>دسترسی شما فعال نیست</h1>
          <p className="muted">
            عضویت شما در این فروشگاه لغو شده یا فروشگاه موقتاً غیرفعال است. اگر فکر می‌کنید اشتباهی رخ داده، با مالک فروشگاه تماس بگیرید.
          </p>
          <form action="/api/logout" method="post">
            <button className="btn" type="submit">خروج</button>
          </form>
        </div>
      </div>
    </main>
  );
}

/** PDF §4: analytics on incomplete or inconsistent data are shown only with a warning. */
export function QualityNotice({ q }: { q: DataQuality }) {
  const items = [
    q.products_without_cost > 0 && `${faInt(q.products_without_cost)} کالای فعال بدون بهای تمام‌شده (سود آن‌ها بیش از واقع نشان داده می‌شود)`,
    q.products_negative_margin > 0 && `${faInt(q.products_negative_margin)} کالا با قیمت فروش کمتر از بها`,
    q.invoices_total_mismatch > 0 && `${faInt(q.invoices_total_mismatch)} فاکتور که جمع کلش با اجزا نمی‌خواند`,
    q.invoices_without_items > 0 && `${faInt(q.invoices_without_items)} فاکتور بدون ردیف کالا`,
    q.open_import_errors > 0 && `${faInt(q.open_import_errors)} ردیف ردشده در ورودهای ۳۰ روز اخیر`,
  ].filter(Boolean) as string[];
  if (items.length === 0) return null;
  return (
    <div className="notice warn-notice" role="status" style={{ marginBlockEnd: 16 }}>
      <strong>کیفیت داده:</strong> تحلیل‌ها با این داده‌ها محاسبه شده‌اند؛ پیش از تصمیم بررسی کنید.
      <ul style={{ margin: '6px 0 0', paddingInlineStart: 18 }}>{items.map((t) => <li key={t}>{t}</li>)}</ul>
      <Link href="/import">مشاهده ورودها و خطاها</Link>
    </div>
  );
}

export function Kpi({ tone, label, value, note }: { tone: string; label: string; value: string; note: string }) {
  return (
    <div className={`kpi ${tone}`}>
      <div className="kpi-label">{label}</div>
      <div className="kpi-value">{value}</div>
      <div className="kpi-note">{note}</div>
    </div>
  );
}
