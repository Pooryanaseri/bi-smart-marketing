import Link from 'next/link';
import { faInt } from '@/lib/format';
import { DEV_ACCOUNTS } from '@/lib/dev-accounts';
import { authConfigFromEnv } from '@/lib/gotrue.mjs';
import { signupEnabled } from '@/lib/local-session';
import { demoLoginEnabled, demoOpen } from '@/lib/auth';
import { jwtSecretOf } from '@/lib/local-auth.mjs';
import { InstallApp } from './install-app';
import { staleSales } from '@/lib/freshness.mjs';
import { BRAND } from '@/lib/brand.mjs';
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
  nodata: 'فروشگاه نمونه هنوز در پایگاه داده نیست. در Supabase → SQL Editor فایل‌های supabase-demo-1.sql و بعد supabase-demo-2.sql را یکی‌یکی اجرا کنید (Run)، بعد همین دکمه را دوباره بزنید (docs/deploy.md).',
  db: 'اپ به پایگاه داده وصل نشد.',
};

/** Why the database refused (src/lib/db-errors.mjs), as the one thing to change; never the raw message. */
const DB_WHY: Record<string, string> = {
  unset: 'RUNTIME_DATABASE_URL در Vercel تنظیم نشده (یا بعد از افزودنش Redeploy نشده است).',
  privileged: 'RUNTIME_DATABASE_URL با کاربر postgres است. اپ فقط با کاربر app_runtime کار می‌کند: در رشته، نام کاربر را app_runtime.<شناسه پروژه> بگذارید.',
  password: 'رمز درست نیست. در Supabase → SQL Editor اجرا کنید: ALTER ROLE app_runtime PASSWORD \'…\'; و همان رمز را در RUNTIME_DATABASE_URL بگذارید. اگر رمز نویسه‌هایی مثل @ # / ? % دارد، رمزی فقط از حروف و عدد بسازید.',
  pooler_user: 'نام کاربر در رشته pooler باید به شکل app_runtime.<شناسه پروژه> باشد (همان شناسه‌ای که در postgres.<شناسه> هست).',
  role: 'کاربر app_runtime در این پایگاه داده نیست: ساختار پایگاه داده (supabase-schema.sql) را اجرا کنید.',
  url: 'RUNTIME_DATABASE_URL درست نوشته نشده. اگر رمز نویسه‌هایی مثل @ # / ? % دارد، رمزی فقط از حروف و عدد بسازید.',
  ssl: 'اتصال امن (SSL) برقرار نشد. اگر در رشته ?sslmode=require هست، آن را بردارید؛ یا گواهی Supabase (Database → SSL Configuration → Download certificate) را در متغیر DB_SSL_CA بگذارید.',
  host: 'نشانی میزبان در RUNTIME_DATABASE_URL پیدا نشد. رشته را دوباره از Supabase → Connect → Session pooler کپی کنید. اگر رمز نویسه‌هایی مثل @ # / ? % دارد، رشته را خراب می‌کند: رمزی فقط از حروف و عدد بسازید.',
  unreachable: 'پایگاه داده جواب نداد. رشته Session pooler (درگاه 5432) را به‌کار ببرید و ببینید پروژه Supabase متوقف (Paused) نباشد.',
  busy: 'اتصال‌های پایگاه داده پر است؛ چند دقیقه دیگر دوباره امتحان کنید.',
  other: 'جزئیات خطا در Vercel → Deployments → Logs است (خطی که با «demo login:» شروع می‌شود).',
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
  ];
  return (
    <div className="notice" style={{ margin: 0, display: 'grid', gap: 6 }}>
      <strong>برای ورود نمایشی این تنظیم‌ها لازم است (در Vercel → Settings → Environment Variables، بعد Redeploy):</strong>
      <ul style={{ margin: 0, paddingInlineStart: 18 }}>
        {items.map(([ok, name, what]) => (
          <li key={name}>{ok ? '✅' : '❌'} <bdi dir="ltr">{name}</bdi>: {what}</li>
        ))}
      </ul>
      <span>راه‌های دیگر ورود: <bdi dir="ltr">AUTH_PROVIDER=local</bdi> (موبایل یا ایمیل و رمز عبور) یا Supabase؛ راهنما: docs/deploy.md</span>
    </div>
  );
}

/** «ورود نمایشی» (0156): the operator's access code and one tap, into the sample store; shown only while it is on. */
export function DemoLogin({ state, why }: { state?: string; why?: string }) {
  if (!demoLoginEnabled()) return null;
  return (
    <form action="/api/demo-login" method="post" className="demo-login" style={{ display: 'grid', gap: 10 }}>
      <strong>ورود سریع به نسخه نمایشی</strong>
      <span className="muted">فروشگاه نمونه «پوشاک نگارین» با داده آماده؛ بدون پیامک و ایمیل{demoOpen() ? '، بدون رمز' : ''}.</span>
      {state && DEMO_STATE[state] && (
        <p className="notice danger-notice" role="alert" style={{ margin: 0 }}>
          {DEMO_STATE[state]}{state === 'db' && <> {DB_WHY[why ?? ''] ?? DB_WHY.other}</>}
        </p>
      )}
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

export function SignedOut({ demo, why }: { demo?: string; why?: string } = {}) {
  const local = process.env.AUTH_PROVIDER === 'local';
  const supabase = !local && Boolean(authConfigFromEnv());
  const dev = devLoginEnabled();
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <InstallApp />
          <div className="brand-hero"><span className="brand-mark" aria-hidden>{BRAND.mark}</span><div><h1 style={{ margin: 0, fontSize: 22 }}>{BRAND.name}</h1><p className="muted" style={{ margin: 0 }}>{BRAND.tagline}</p></div></div>
          <DemoLogin state={demo} why={why} />
          {(local || supabase) && (
            <>
              <p className="muted" style={{ margin: 0 }}>{local ? 'با شماره همراه یا ایمیل و رمز عبور وارد شوید.' : 'ورود قدیمی Supabase با کد تأیید.'}</p>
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

/**
 * No sale for 2+ days (lib/freshness.mjs): what that does to the page, and the three quickest ways to record sales.
 * Said once, at the top of «امروز»; a store that never sold sees the setup steps instead.
 */
export function StaleNotice({ lastPurchaseAt, asOf, bale }: { lastPurchaseAt: string | null; asOf: string; bale: boolean }) {
  const s = staleSales(lastPurchaseAt, asOf);
  if (!s) return null;
  return (
    <div className="notice warn-notice stale-notice" role="status" style={{ marginBlockEnd: 16 }}>
      <p style={{ margin: 0 }}><strong>{s.text}</strong></p>
      <div className="inline-form" style={{ marginBlockStart: 8 }}>
        <Link href="/sell" className="btn btn-primary">ثبت فروش</Link>
        {bale && <Link href="/sell#bale" className="btn">ثبت از بله</Link>}
        <Link href="/import" className="btn">فایل فروش از نرم‌افزار حسابداری</Link>
      </div>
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
