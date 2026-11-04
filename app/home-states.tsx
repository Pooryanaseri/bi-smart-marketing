import Link from 'next/link';
import { faInt } from '@/lib/format';
import { DEV_ACCOUNTS } from '@/lib/dev-accounts';
import { authConfigFromEnv } from '@/lib/gotrue.mjs';
import { signupEnabled } from '@/lib/local-session';
import { demoLoginEnabled, demoOpen } from '@/lib/auth';
import { jwtSecretOf } from '@/lib/local-auth.mjs';
import type { DataQuality } from '@/modules/ingestion';

// Shared by the home page («امروز») and the store report (/report).

function devLoginEnabled() {
  return process.env.NODE_ENV !== 'production' && process.env.DEV_LOGIN_ENABLED === 'true';
}

/**
 * Not signed in: the way in that this deployment has (the store's own login by code — AUTH_PROVIDER=local — or
 * Supabase's email login, or the sample users in development), signing up when it is open, and the free scan.
 */
const DEMO_STATE: Record<string, string> = {
  code: 'رمز ورود نمایشی درست نیست. همان مقدار DEMO_ACCESS_CODE در Vercel را بنویسید (زبان صفحه‌کلید را هم ببینید)؛ اگر تازه عوضش کرده‌اید، Redeploy لازم است.',
  rate: 'تلاش‌ها زیاد بود؛ ده دقیقه دیگر دوباره امتحان کنید.',
  nodata: 'فروشگاه نمونه هنوز ساخته نشده است. یک بار «npm run demo:setup» را اجرا کنید (docs/deploy.md).',
  db: 'اپ به پایگاه داده وصل نشد. RUNTIME_DATABASE_URL را بررسی کنید: کاربر app_runtime با رمزی که در Supabase برایش گذاشته‌اید (docs/deploy.md).',
};

/**
 * What a fresh deployment still lacks for a login, by variable NAME only (never a value), shown only while no login
 * works yet: so the operator sees at once which setting to add instead of guessing.
 */
function SetupChecklist() {
  const prod = process.env.NODE_ENV === 'production';
  const items: [boolean, string, string][] = [
    [demoOpen() || (process.env.DEMO_ACCESS_CODE ?? '').trim().length >= 6, 'DEMO_LOGIN=open', 'ورود نمایشی بدون رمز (یا DEMO_ACCESS_CODE: رمز دست‌کم ۶ نویسه)'],
    [jwtSecretOf().length >= 32, 'JWT_SECRET', 'یک رشته تصادفی دست‌کم ۳۲ نویسه (SESSION_SECRET هم پذیرفته می‌شود)'],
    [!prod || Boolean(process.env.RUNTIME_DATABASE_URL?.trim()), 'RUNTIME_DATABASE_URL', 'اتصال اپ با کاربر app_runtime (نه postgres)'],
    [Boolean(process.env.ANALYTICS_AS_OF?.trim()), 'ANALYTICS_AS_OF', 'برای داده نمونه: 2026-10-01'],
  ];
  return (
    <div className="notice" style={{ margin: 0, display: 'grid', gap: 6 }}>
      <strong>برای ورود نمایشی این تنظیم‌ها لازم است (در Vercel → Settings → Environment Variables، بعد Redeploy):</strong>
      <ul style={{ margin: 0, paddingInlineStart: 18 }}>
        {items.map(([ok, name, what]) => (
          <li key={name}>{ok ? '✅' : '❌'} <bdi dir="ltr">{name}</bdi>: {what}</li>
        ))}
      </ul>
      <span>راه‌های دیگر ورود: <bdi dir="ltr">AUTH_PROVIDER=local</bdi> (کد پیامک یا ایمیل) یا Supabase؛ راهنما: docs/deploy.md</span>
    </div>
  );
}

/** «ورود نمایشی» (0156): the operator's access code and one tap, into the sample store; shown only while it is on. */
export function DemoLogin({ state }: { state?: string }) {
  if (!demoLoginEnabled()) return null;
  return (
    <form action="/api/demo-login" method="post" className="demo-login" style={{ display: 'grid', gap: 10 }}>
      <strong>ورود سریع به نسخه نمایشی</strong>
      <span className="muted">فروشگاه نمونه «پوشاک نگارین» با داده آماده؛ بدون پیامک و ایمیل{demoOpen() ? '، بدون رمز' : ''}.</span>
      {state && DEMO_STATE[state] && <p className="notice danger-notice" role="alert" style={{ margin: 0 }}>{DEMO_STATE[state]}</p>}
      {!demoOpen() && (
        <label style={{ display: 'grid', gap: 4 }}>رمز ورود نمایشی
          <input name="code" type="text" autoComplete="off" autoCapitalize="off" spellCheck={false} required dir="ltr" />
        </label>
      )}
      <div className="inline-form">
        <button type="submit" name="account" value="negarin-owner" className="btn btn-primary">ورود به‌عنوان مالک</button>
        <button type="submit" name="account" value="negarin-staff" className="btn">ورود به‌عنوان کارمند</button>
      </div>
    </form>
  );
}

export function SignedOut({ demo }: { demo?: string } = {}) {
  const local = process.env.AUTH_PROVIDER === 'local';
  const supabase = !local && Boolean(authConfigFromEnv());
  const dev = devLoginEnabled();
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <h1 style={{ margin: 0, fontSize: 20 }}>ورود به هوش تجاری فروشگاه</h1>
          <DemoLogin state={demo} />
          {(local || supabase) && (
            <>
              <p className="muted" style={{ margin: 0 }}>با کدی که به {local ? 'شماره همراه یا ایمیل' : 'ایمیل'} شما فرستاده می‌شود وارد شوید؛ رمز لازم نیست.</p>
              <Link href="/login" className="btn btn-primary">ورود</Link>
            </>
          )}
          {signupEnabled() && <Link href="/signup" className="btn">ساختن حساب فروشگاه (۱۴ روز رایگان)</Link>}
          {dev && (
            <form action="/api/dev-login" method="post" style={{ display: 'grid', gap: 8 }}>
              <p className="muted" style={{ margin: 0 }}>محیط توسعه: ورود با یکی از کاربران نمونه.</p>
              {Object.entries(DEV_ACCOUNTS).map(([key, a]) => (
                <button key={key} className="btn btn-primary" name="account" value={key} type="submit">
                  ورود به‌عنوان {a.label}
                </button>
              ))}
            </form>
          )}
          {!local && !supabase && !dev && !demoLoginEnabled() && <SetupChecklist />}
          <p className="muted" style={{ margin: 0 }}>هنوز حساب ندارید؟ <Link href="/scan">اول یک اسکن رایگان از فروشتان بگیرید (بدون ثبت‌نام)</Link></p>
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
