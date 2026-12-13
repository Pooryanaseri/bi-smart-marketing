import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { getSessionClaims, LOGIN_EMAIL_COOKIE } from '@/lib/auth';
import Link from 'next/link';
import { authProvider, displayIdentifier } from '@/lib/local-auth.mjs';
import { signupEnabled } from '@/lib/local-session';
import { demoLoginEnabled } from '@/lib/auth';
import { DemoLogin } from '../home-states';
import { requestCodeAction, restartLoginAction, verifyCodeAction } from './actions';

export const dynamic = 'force-dynamic';

const ERRORS: Record<string, string> = {
  email: 'نشانی ایمیل درست نیست.',
  identifier: 'ایمیل یا شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
  code: 'کد درست نیست یا منقضی شده است. کد تازه‌ترین پیامک یا ایمیل را وارد کنید.',
  rate: 'تعداد تلاش‌ها زیاد بود. چند دقیقه بعد دوباره امتحان کنید.',
  expired: 'مهلت ورود تمام شد. دوباره شروع کنید.',
  membership: 'عضویت فعالی پیدا نشد. با مدیر تیم یا مالک فروشگاه تماس بگیرید.',
  unavailable: 'سرویس ورود الان در دسترس نیست. کمی بعد دوباره امتحان کنید.',
};

export default async function LoginPage({ searchParams }: { searchParams: Promise<{ step?: string; error?: string; team?: string }> }) {
  if (await getSessionClaims('/login')) redirect('/');
  const { step, error, team } = await searchParams;
  const email = (await cookies()).get(LOGIN_EMAIL_COOKIE)?.value;
  const enabled = authProvider() !== null;
  const codeStep = step === 'code' && Boolean(email);

  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ورود</h1>
          {team === '1' ? (
            <p className="notice">روش ورود تیم کیمیا · <bdi>{authProvider() ?? 'پیکربندی نشده'}</bdi></p>
          ) : <DemoLogin />}
          {!enabled ? (demoLoginEnabled() ? null : (
            <p className="notice">ورود هنوز تنظیم نشده است: AUTH_PROVIDER=local (با پنل پیامک و/یا SMTP)، یا SUPABASE_URL و SUPABASE_ANON_KEY.</p>
          )) : (
            <>
              {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
              {codeStep ? (
                <>
                  <p className="muted">کدی را که {email!.startsWith('+98') ? 'با پیامک به' : 'به'} <bdi dir="ltr">{displayIdentifier(email!)}</bdi> فرستادیم وارد کنید.</p>
                  <form action={verifyCodeAction} className="login-form">
                    <label htmlFor="code">کد یک‌بارمصرف</label>
                    <input id="code" name="code" className="input" inputMode="numeric" autoComplete="one-time-code"
                      pattern="[0-9۰-۹٠-٩]{6,10}" required autoFocus dir="ltr" />
                    <button className="btn btn-primary" type="submit">ورود</button>
                  </form>
                  <form action={restartLoginAction}>
                    <button className="btn" type="submit">شماره یا ایمیل دیگری وارد می‌کنم</button>
                  </form>
                </>
              ) : (
                <>
                  <p className="muted">
                    شماره همراه یا ایمیل ثبت‌شدهٔ خود را وارد کنید. یک کد یک‌بارمصرف برایتان می‌فرستیم.
                    اعضای تیم کیمیا از همین‌جا وارد می‌شوند و نیازی به ثبت فروشگاه ندارند.
                  </p>
                  <form action={requestCodeAction} className="login-form">
                    <label htmlFor="email">شماره همراه یا ایمیل</label>
                    <input id="email" name="email" type="text" className="input" autoComplete="username" required autoFocus dir="ltr" />
                    <button className="btn btn-primary" type="submit">فرستادن کد</button>
                  </form>
                  {signupEnabled() && <p className="muted">فروشگاهتان هنوز حساب ندارد؟ <Link href="/signup">ساختن حساب (۱۴ روز رایگان)</Link> · <Link href="/scan">اول اسکن رایگان فروشتان</Link></p>}
                </>
              )}
            </>
          )}
        </div>
      </div>
    </main>
  );
}
