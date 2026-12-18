import { FilterLink } from "../filter-link";
import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { getSessionClaims, LOGIN_EMAIL_COOKIE } from '@/lib/auth';
import Link from 'next/link';
import { authProvider, displayIdentifier } from '@/lib/local-auth.mjs';
import { signupEnabled } from '@/lib/local-session';
import { demoLoginEnabled } from '@/lib/auth';
import { DemoLogin } from '../home-states';
import { requestCodeAction, restartLoginAction, verifyCodeAction, passwordLoginAction, confirmPasswordAction } from './actions';

export const dynamic = 'force-dynamic';
const ERRORS: Record<string,string> = {
  email:'نشانی ایمیل درست نیست.', identifier:'ایمیل یا شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
  code:'کد درست نیست یا منقضی شده است. در صورت پایان مهلت دوباره شروع کنید.',
  rate:'تعداد تلاش‌ها زیاد بود. ۱۵ دقیقه بعد دوباره امتحان کنید.', expired:'مهلت ورود تمام شد. دوباره شروع کنید.',
  membership:'عضویت فعالی پیدا نشد. با مدیر تیم یا مالک فروشگاه تماس بگیرید.', unavailable:'سرویس ورود الان در دسترس نیست. کمی بعد دوباره امتحان کنید.',
  credentials:'اطلاعات ورود درست نیست یا هنوز رمز عبور تعیین نشده است.', password_length:'رمز باید حداقل ۱۵ نویسه باشد و تکرار آن یکسان باشد.',
};
export default async function LoginPage({searchParams}:{searchParams:Promise<{step?:string;error?:string;team?:string}>}) {
  if (await getSessionClaims('/login')) redirect('/');
  const {step,error,team} = await searchParams;
  const jar = await cookies();
  const email = jar.get(LOGIN_EMAIL_COOKIE)?.value;
  const provider = authProvider(), local = provider === 'local';
  const codeStep = step === 'code' && Boolean(email);
  const mfaStep = local && step === 'mfa' && Boolean(jar.get('bi_password_challenge')?.value);
  return <main className="shell"><div className="card login"><div className="card-body">
    <div className="brand" style={{marginBlockEnd:12}}><span className="brand-mark" aria-hidden="true">ک</span><div><h1 style={{margin:0,fontSize:21}}>ورود به کیمیا</h1><span className="muted">مدیریت هوشمند کسب‌وکار</span></div></div>
    {team === '1' ? <p className="muted">ورود اعضای تیم کیمیا · <bdi>{provider ?? 'پیکربندی نشده'}</bdi></p> : <DemoLogin />}
    {!provider ? (demoLoginEnabled() ? null : <p className="notice">ورود هنوز تنظیم نشده است. مدیر سرور باید سرویس ورود را فعال کند.</p>) : <>
      {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
      {step === 'ready' && local && <p className="notice success-notice" role="status">رمز عبور تعیین شد. حالا با شماره همراه یا ایمیل و رمز جدید وارد شوید.</p>}
      {mfaStep ? <>
        <p className="muted">برای تکمیل ورود، کد ارسال‌شده به راه ارتباطی اصلی ثبت‌شده در حساب را وارد کنید.</p>
        <form action={confirmPasswordAction} className="login-form"><label htmlFor="mfa-code">کد تأیید</label><input id="mfa-code" name="code" inputMode="numeric" autoComplete="one-time-code" pattern="[0-9۰-۹٠-٩]{6}" dir="ltr" required autoFocus/><button className="btn btn-primary">تأیید و ورود</button></form>
        <form action={restartLoginAction}><button className="btn">شروع مجدد ورود</button></form>
      </> : codeStep ? <>
        <p className="muted">در صورت معتبر بودن حساب، کد به <bdi dir="ltr">{displayIdentifier(email!)}</bdi> فرستاده می‌شود.</p>
        <form action={verifyCodeAction} className="login-form">
          <label htmlFor="code">کد یک‌بارمصرف</label><input id="code" name="code" inputMode="numeric" autoComplete="one-time-code" pattern="[0-9۰-۹٠-٩]{6,10}" required autoFocus dir="ltr"/>
          {local && <><label htmlFor="new-password">رمز عبور جدید (حداقل ۱۵ نویسه)</label><input id="new-password" name="password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr"/>
          <label htmlFor="repeat-password">تکرار رمز عبور</label><input id="repeat-password" name="confirm_password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr"/></>}
          <button className="btn btn-primary">{local ? 'تعیین رمز عبور' : 'ورود'}</button>
        </form><form action={restartLoginAction}><button className="btn">شماره یا ایمیل دیگری وارد می‌کنم</button></form>
      </> : local && step !== 'setup' ? <>
        <p className="muted">با شماره همراه یا ایمیل ثبت‌شده وارد شوید. نوع حساب به‌صورت خودکار تشخیص داده می‌شود.</p>
        <form action={passwordLoginAction} className="login-form">
          <label htmlFor="email">شماره همراه یا ایمیل</label><input id="email" name="email" type="text" autoComplete="username" required dir="ltr" autoFocus/>
          <label htmlFor="password">رمز عبور</label><input id="password" name="password" type="password" autoComplete="current-password" maxLength={512} required dir="ltr"/>
          <label className="consent-check"><input type="checkbox" name="remember" value="yes" defaultChecked={Boolean(jar.get('bi_trusted_device')?.value)}/> این دستگاه شخصی و مورد اعتماد من است (۳۰ روز، به‌جز حساب مدیر و سرپرست)</label>
          <button className="btn btn-primary">ورود به کیمیا</button>
        </form><p><FilterLink href="/login?step=setup">ورود اول / تعیین یا بازیابی رمز عبور</FilterLink></p>
        <p className="muted">مدیران و سرپرستان در صورت فراموشی رمز با مسئول امن سرور تماس بگیرند.</p>
      </> : <>
        <p className="muted">{local ? 'راه ارتباطی اصلی ثبت‌شده (در صورت ثبت موبایل، شماره همراه) را وارد کنید تا کد تعیین رمز دریافت کنید.' : 'شماره همراه یا ایمیل ثبت‌شده را وارد کنید تا کد دریافت کنید.'}</p>
        <form action={requestCodeAction} className="login-form"><label htmlFor="email">شماره همراه یا ایمیل</label><input id="email" name="email" type="text" autoComplete="username" required autoFocus dir="ltr"/><button className="btn btn-primary">فرستادن کد</button></form>
        {local && <p><FilterLink href="/login">بازگشت به ورود با رمز</FilterLink></p>}
      </>}
      {signupEnabled() && !codeStep && !mfaStep && <p className="muted">فروشگاهتان هنوز حساب ندارد؟ <Link href="/signup">ساختن حساب (۱۴ روز رایگان)</Link> · <Link href="/scan">اول اسکن رایگان فروشتان</Link></p>}
    </>}
  </div></div></main>;
}
