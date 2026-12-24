import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { signupEnabled } from '@/lib/local-session';
import { BRAND } from '@/lib/brand.mjs';
import { signupAction } from '../login/actions';
import { IndustryPicker } from '../industry-picker';

export const dynamic = 'force-dynamic';

const ERRORS: Record<string, string> = {
  email: 'نشانی ایمیل درست نیست.',
  phone: 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
  contact: 'شماره همراه یا ایمیل (یا هر دو) را وارد کنید.',
  store: 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.',
  industry: 'صنف فروشگاه را انتخاب کنید (اگر در فهرست نیست، «سایر»).',
  terms: 'برای ساختن حساب، شرایط استفاده و حریم خصوصی را بخوانید و بپذیرید.',
  rate: 'تعداد تلاش‌ها زیاد بود. کمی بعد دوباره امتحان کنید.',
  unavailable: 'سرویس ثبت‌نام در دسترس نیست.',
  conflict: 'این مشخصات قابل ثبت نیست. اگر حساب دارید وارد شوید یا با مدیر تماس بگیرید.',
  password_length: 'رمز باید حداقل ۱۵ نویسه و با تکرار آن یکسان باشد.',
};

/** A seller starts alone (0116): store name + email; the store exists once the emailed code is entered. */
export default async function SignupPage({ searchParams }: { searchParams: Promise<{ error?: string }> }) {
  if (await getSessionClaims('/signup')) redirect('/');
  if (!signupEnabled()) redirect('/login');
  const { error } = await searchParams;
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ساختن حساب فروشگاه در {BRAND.name}</h1>
          <p className="muted" style={{ margin: 0 }}>{BRAND.tagline}.</p>
          <p className="muted">۱۴ روز رایگان، بدون کارت بانکی. بعد از آن اگر بخواهید ادامه دهید، برای ثبت اشتراک با مدیر اپ هماهنگ کنید. اگر نه، داده‌تان پاک نمی‌شود و کار خودکار متوقف می‌شود.</p>
          {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
          <form action={signupAction} className="login-form">
            <label htmlFor="store">نام فروشگاه</label>
            <input id="store" name="store" className="input" required minLength={2} maxLength={80} autoComplete="organization" autoFocus />
            <IndustryPicker />
            <p className="muted" style={{ margin: 0 }}>منو، مرزهای تحلیل، دسته‌بندی کالا و لحن پیام‌ها برای همین صنف چیده می‌شود؛ بعداً از تنظیمات عوض می‌شود.</p>
            <label htmlFor="phone">شماره همراه شما (مالک)</label>
            <input id="phone" name="phone" type="tel" inputMode="tel" className="input" autoComplete="tel" placeholder="۰۹۱۲۱۲۳۴۵۶۷" dir="ltr" />
            <label htmlFor="email">ایمیل (اختیاری اگر شماره را داده‌اید)</label>
            <input id="email" name="email" type="email" className="input" autoComplete="email" dir="ltr" />
            <p className="muted" style={{ margin: 0 }}>رمز شخصی خود را تعیین کنید. موبایل و ایمیل خوداظهاری‌اند و برای بازیابی هویت یا اعطای دسترسی به کسب‌وکار دیگر، بررسی انسانی لازم است.</p>
            <label htmlFor="password">رمز عبور (حداقل ۱۵ نویسه)</label>
            <input id="password" name="password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr"/>
            <label htmlFor="confirm_password">تکرار رمز عبور</label>
            <input id="confirm_password" name="confirm_password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr"/>
            <label style={{ display: 'flex', gap: 8, alignItems: 'start' }}>
              <input type="checkbox" name="terms" value="yes" required />
              <span><Link href="/terms" target="_blank">شرایط استفاده</Link> و <Link href="/privacy" target="_blank">حریم خصوصی</Link> را خوانده‌ام و می‌پذیرم.</span>
            </label>
            <button className="btn btn-primary" type="submit">ساخت حساب</button>
          </form>
          <p className="muted">حساب دارید؟ <Link href="/login">ورود</Link> · مطمئن نیستید؟ <Link href="/scan">اول فروشتان را رایگان اسکن کنید</Link></p>
        </div>
      </div>
    </main>
  );
}
