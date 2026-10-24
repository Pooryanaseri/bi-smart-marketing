import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { getSessionClaims, LOGIN_EMAIL_COOKIE } from '@/lib/auth';
import Link from 'next/link';
import { authProvider } from '@/lib/local-auth.mjs';
import { signupEnabled } from '@/lib/local-session';
import { requestCodeAction, restartLoginAction, verifyCodeAction } from './actions';

export const dynamic = 'force-dynamic';

const ERRORS: Record<string, string> = {
  email: 'نشانی ایمیل درست نیست.',
  code: 'کد درست نیست یا منقضی شده است. کد تازه‌ترین ایمیل را وارد کنید.',
  rate: 'تعداد تلاش‌ها زیاد بود. چند دقیقه بعد دوباره امتحان کنید.',
  expired: 'مهلت ورود تمام شد. ایمیل را دوباره وارد کنید.',
  membership: 'این حساب به هیچ فروشگاه فعالی وصل نیست. از مالک فروشگاه بخواهید شما را اضافه کند.',
  unavailable: 'سرویس ورود الان در دسترس نیست. کمی بعد دوباره امتحان کنید.',
};

export default async function LoginPage({ searchParams }: { searchParams: Promise<{ step?: string; error?: string }> }) {
  if (await getSessionClaims()) redirect('/');
  const { step, error } = await searchParams;
  const email = (await cookies()).get(LOGIN_EMAIL_COOKIE)?.value;
  const enabled = authProvider() !== null;
  const codeStep = step === 'code' && Boolean(email);

  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ورود به داشبورد</h1>
          {!enabled ? (
            <p className="notice">ورود با ایمیل هنوز تنظیم نشده است: AUTH_PROVIDER=local با SMTP_URL و MAIL_FROM، یا SUPABASE_URL و SUPABASE_ANON_KEY.</p>
          ) : (
            <>
              {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
              {codeStep ? (
                <>
                  <p className="muted">کدی را که به <bdi dir="ltr">{email}</bdi> فرستادیم وارد کنید.</p>
                  <form action={verifyCodeAction} className="login-form">
                    <label htmlFor="code">کد یک‌بارمصرف</label>
                    <input id="code" name="code" className="input" inputMode="numeric" autoComplete="one-time-code"
                      pattern="[0-9۰-۹٠-٩]{6,10}" required autoFocus dir="ltr" />
                    <button className="btn btn-primary" type="submit">ورود</button>
                  </form>
                  <form action={restartLoginAction}>
                    <button className="btn" type="submit">ایمیل دیگری وارد می‌کنم</button>
                  </form>
                </>
              ) : (
                <>
                  <p className="muted">
                    ایمیل خودتان را وارد کنید (مالک، یا ایمیلی که مالک برای شما ثبت کرده است). یک کد یک‌بارمصرف برایتان می‌فرستیم.
                    فروشگاه و نقش شما را سرور از عضویت ثبت‌شده تعیین می‌کند.
                  </p>
                  <form action={requestCodeAction} className="login-form">
                    <label htmlFor="email">ایمیل</label>
                    <input id="email" name="email" type="email" className="input" autoComplete="email" required autoFocus dir="ltr" />
                    <button className="btn btn-primary" type="submit">فرستادن کد</button>
                  </form>
                  {signupEnabled() && <p className="muted">فروشگاهتان هنوز حساب ندارد؟ <Link href="/signup">ساختن حساب (۱۴ روز رایگان)</Link></p>}
                </>
              )}
            </>
          )}
        </div>
      </div>
    </main>
  );
}
