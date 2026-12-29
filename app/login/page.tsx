import { ActivationForm } from './activate';
import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { getSessionClaims, LOGIN_EMAIL_COOKIE, demoLoginEnabled } from '@/lib/auth';
import Link from 'next/link';
import { FilterLink } from '../filter-link';
import { authProvider, displayIdentifier } from '@/lib/local-auth.mjs';
import { signupEnabled } from '@/lib/local-session';
import { DemoLogin } from '../home-states';
import { requestCodeAction, restartLoginAction, verifyCodeAction, passwordLoginAction, changePasswordAction } from './actions';

export const dynamic='force-dynamic';
const ERRORS:Record<string,string> = {
 identifier:'ایمیل یا شماره همراه درست نیست.',
 code:'کد درست نیست یا منقضی شده است.',
 rate:'تعداد تلاش‌ها زیاد بود. ۱۵ دقیقه بعد تلاش کنید.',
 expired:'مهلت ورود تمام شد.',
 membership:'عضویت فعالی پیدا نشد. با مدیر یا مالک تماس بگیرید.',
 unavailable:'سرویس ورود الان در دسترس نیست.',
 credentials:'شناسه یا رمز درست نیست. برای ورود اول، پیوند خصوصی دعوت را باز کنید.',
 password_length:'رمز جدید باید حداقل ۱۵ نویسه، متفاوت از رمز قبلی و با تکرار آن یکسان باشد.',
};
export default async function LoginPage({searchParams}:{searchParams:Promise<{step?:string;error?:string;team?:string}>}) {
 if(await getSessionClaims('/login'))redirect('/');
 const {step,error,team}=await searchParams;
 const jar=await cookies(),email=jar.get(LOGIN_EMAIL_COOKIE)?.value,provider=authProvider(),local=provider==='local';
 const change=local&&(step==='change'||step==='setup');
 return <main className="shell"><div className="card login"><div className="card-body">
  <div className="brand" style={{marginBlockEnd:12}}><span className="brand-mark" aria-hidden="true">ک</span><div><h1 style={{margin:0,fontSize:21}}>ورود به کیمیا</h1><span className="muted">مدیریت هوشمند کسب‌وکار</span></div></div>
  {team==='1'?<p className="muted">ورود اعضای تیم کیمیا · <bdi>{provider??'پیکربندی نشده'}</bdi></p>:<DemoLogin/>}
  {error&&ERRORS[error]&&<p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
  {local?<>
   {step==='ready'&&<p className="notice success-notice" role="status">رمز عبور تعیین شد. اکنون وارد شوید.</p>}
   {step==='activate'?<ActivationForm/>:change?<><h2>تغییر رمز حساب قبلی</h2><p className="muted">این فرم برای حساب‌های دارای رمز است. اگر دعوت‌نامه دارید، خود پیوند را باز کنید.</p>
    <form action={changePasswordAction} className="login-form">
     <label htmlFor="email">شماره همراه یا ایمیل</label><input id="email" name="email" type="text" defaultValue={email??''} autoComplete="username" required dir="ltr"/>
     <label htmlFor="current">رمز فعلی یا رمز موقت قدیمی</label><input id="current" name="current_password" type="password" autoComplete="current-password" maxLength={512} required dir="ltr"/>
     <label htmlFor="password">رمز جدید (حداقل ۱۵ نویسه)</label><input id="password" name="password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr"/>
     <label htmlFor="confirm">تکرار رمز جدید</label><input id="confirm" name="confirm_password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr"/>
     <button className="btn btn-primary">ذخیره رمز شخصی</button>
    </form><p><FilterLink href="/login">بازگشت به ورود</FilterLink></p>
   </>:<>
    <p className="muted">با شماره همراه یا ایمیل و رمز عبور وارد شوید. نقش شما خودکار تشخیص داده می‌شود.</p>
    <form action={passwordLoginAction} className="login-form">
     <label htmlFor="email">شماره همراه یا ایمیل</label><input id="email" name="email" type="text" autoComplete="username" required dir="ltr" autoFocus/>
     <label htmlFor="password">رمز عبور</label><input id="password" name="password" type="password" autoComplete="current-password" maxLength={512} required dir="ltr"/>
     <button className="btn btn-primary">ورود به کیمیا</button>
    </form>
    <p><FilterLink href="/login?step=activate">اولین ورود با دعوت‌نامه</FilterLink> · <FilterLink href="/login?step=change">تغییر رمز قبلی</FilterLink></p>
    <p className="muted">برای اولین ورود، پیوند خصوصی دریافت‌شده را باز کنید. اگر پیوند ندارید یا رمز را فراموش کرده‌اید با مسئول مجاز حساب تماس بگیرید.</p>
   </>}
   {!signupEnabled() && <p>برای ثبت کسب‌وکار با مدیر کیمیا هماهنگ کنید. برای ورود نخست از پیوند خصوصی مدیر استفاده کنید.</p>}{signupEnabled()&&!change&&<p className="muted">فروشگاه‌تان حساب ندارد؟ <Link href="/signup">ساختن حساب (۱۴ روز رایگان)</Link> · <Link href="/scan">اسکن رایگان فروش</Link></p>}
  </>:provider==='supabase'?<>
   {step==='code'&&email?<><p>کد ارسال‌شده به <bdi>{displayIdentifier(email)}</bdi> را وارد کنید.</p><form action={verifyCodeAction} className="login-form"><label>کد ورود<input name="code" inputMode="numeric" autoComplete="one-time-code" required dir="ltr"/></label><button className="btn btn-primary">ورود</button></form><form action={restartLoginAction}><button className="btn">شروع مجدد</button></form></>:<form action={requestCodeAction} className="login-form"><label>ایمیل یا موبایل<input name="email" dir="ltr" required/></label><button className="btn btn-primary">ارسال کد (ورود قدیمی Supabase)</button></form>}
  </>:demoLoginEnabled()?null:<p className="notice">ورود هنوز تنظیم نشده است. مدیر سرور باید سرویس ورود را فعال کند.</p>}
 </div></div></main>;
}
