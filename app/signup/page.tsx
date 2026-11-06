import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { signupEnabled } from '@/lib/local-session';
import { signupAction } from '../login/actions';
import { industryOptions } from '@/lib/industry-kits.mjs';

export const dynamic = 'force-dynamic';

const ERRORS: Record<string, string> = {
  email: 'نشانی ایمیل درست نیست.',
  phone: 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).',
  contact: 'شماره همراه یا ایمیل (یا هر دو) را وارد کنید.',
  store: 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.',
  industry: 'صنف فروشگاه را انتخاب کنید (اگر در فهرست نیست، «سایر»).',
  terms: 'برای ساختن حساب، شرایط استفاده و حریم خصوصی را بخوانید و بپذیرید.',
  rate: 'تعداد تلاش‌ها زیاد بود. کمی بعد دوباره امتحان کنید.',
  unavailable: 'فرستادن ایمیل الان ممکن نشد. کمی بعد دوباره امتحان کنید.',
};

/** A seller starts alone (0116): store name + email; the store exists once the emailed code is entered. */
export default async function SignupPage({ searchParams }: { searchParams: Promise<{ error?: string }> }) {
  if (await getSessionClaims()) redirect('/');
  if (!signupEnabled()) redirect('/login');
  const { error } = await searchParams;
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ساختن حساب فروشگاه</h1>
          <p className="muted">۱۴ روز رایگان، بدون کارت بانکی. بعد از آن اگر بخواهید ادامه دهید، اشتراک را پرداخت می‌کنید. اگر نه، داده‌تان پاک نمی‌شود و کار خودکار متوقف می‌شود.</p>
          {error && ERRORS[error] && <p className="notice danger-notice" role="alert">{ERRORS[error]}</p>}
          <form action={signupAction} className="login-form">
            <label htmlFor="store">نام فروشگاه</label>
            <input id="store" name="store" className="input" required minLength={2} maxLength={80} autoComplete="organization" autoFocus />
            <label htmlFor="industry">صنف فروشگاه</label>
            <select id="industry" name="industry" className="input" required defaultValue="">
              <option value="" disabled>انتخاب کنید</option>
              {industryOptions().map((g) => (
                <optgroup key={g.group} label={g.group}>
                  {g.options.map((o) => <option key={o.value} value={o.value}>{o.label}</option>)}
                </optgroup>
              ))}
            </select>
            <p className="muted" style={{ margin: 0 }}>منو، آستانه‌های تحلیل، دسته‌بندی کالا و لحن پیام‌ها برای همین صنف چیده می‌شود؛ بعداً از تنظیمات عوض می‌شود.</p>
            <label htmlFor="phone">شماره همراه شما (مالک)</label>
            <input id="phone" name="phone" type="tel" inputMode="tel" className="input" autoComplete="tel" placeholder="۰۹۱۲۱۲۳۴۵۶۷" dir="ltr" />
            <label htmlFor="email">ایمیل (اختیاری اگر شماره را داده‌اید)</label>
            <input id="email" name="email" type="email" className="input" autoComplete="email" dir="ltr" />
            <p className="muted" style={{ margin: 0 }}>کد ورود به شماره همراه پیامک می‌شود؛ اگر فقط ایمیل بدهید، به ایمیل. بعداً با هر کدام وارد می‌شوید.</p>
            <label style={{ display: 'flex', gap: 8, alignItems: 'start' }}>
              <input type="checkbox" name="terms" value="yes" required />
              <span><Link href="/terms" target="_blank">شرایط استفاده</Link> و <Link href="/privacy" target="_blank">حریم خصوصی</Link> را خوانده‌ام و می‌پذیرم.</span>
            </label>
            <button className="btn btn-primary" type="submit">فرستادن کد</button>
          </form>
          <p className="muted">حساب دارید؟ <Link href="/login">ورود</Link> · مطمئن نیستید؟ <Link href="/scan">اول فروشتان را رایگان اسکن کنید</Link></p>
        </div>
      </div>
    </main>
  );
}
