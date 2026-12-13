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
  membership: 'این حساب به هیچ فروشگاه فعالی وصل نیست. از مالک فروشگاه بخواهید شما را اضافه کند.',
  unavailable: 'سرویس ورود الان در دسترس نیست. کمی بعد دوباره امتحان کنید.',
};

export default async function LoginPage({ searchParams }: { searchParams: Promise<{ step?: string; error?: string }> }) {
  if (await getSessionClaims('/login')) redirect('/');
  const { step, error } = await searchParams;
  const email = (await cookies()).get(LOGIN_EMAIL_COOKIE)?.value;
  const enabled = authProvider() !== null;
  const local = authProvider() === 'local';
  const codeStep = step === 'code' && Boolean(email);

  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ورود</h1>
          <DemoLogin />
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
                    {local ? 'شماره همراه یا ایمیلی را وارد کنید که با آن ثبت‌نام کرده‌اید یا مالک فروشگاه برای شما ثبت کرده است.' : 'ایمیلی را وارد کنید که مالک فروشگاه برای شما ثبت کرده است.'} یک کد یک‌بارمصرف برایتان می‌فرستیم.
                    فروشگاه و نقش شما را سرور از عضویت ثبت‌شده تعیین می‌کند.
                  </p>
                  <form action={requestCodeAction} className="login-form">
                    <label htmlFor="email">{local ? 'شماره همراه یا ایمیل' : 'ایمیل'}</label>
                    <input id="email" name="email" type={local ? 'text' : 'email'} className="input" autoComplete={local ? 'username' : 'email'} required autoFocus dir="ltr" />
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
