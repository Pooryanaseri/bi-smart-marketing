import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { GLOSSARY } from '@/lib/plain-words.mjs';

export const dynamic = 'force-dynamic';

type Step = [string, string, string];                  // what to do, where, why (one short line)
const ROLES: { key: string; title: string; who: string; parts: { when: string; steps: Step[] }[] }[] = [
  { key: 'owner', title: 'مالک فروشگاه', who: 'مربی پیشنهادها را بررسی می‌کند. در اقدامات نیازمند اجازه، رضایت خود را ثبت کنید و پس از اجرا نتیجه را وارد کنید.', parts: [
    { when: 'شناخت اولیه (اختیاری)', steps: [['مسئله را از پرونده رشد انتخاب کنید', '/growth/diagnosis', 'در فرم انتخابی، مسئله مشترک است. یادداشت خصوصی را از بخش سایر موارد ثبت کنید.']] },
    { when: 'روز اول (یک بار)', steps: [
      ['صنف ثبت‌شده توسط مدیر را بررسی کنید', '/settings#profile-h', 'منو و پیشنهادها برای صنف شما چیده می‌شود'],
      ['کالاها را وارد کنید', '/products', 'یکی‌یکی، یا یکجا با فایل از «ورود داده»'],
      ['فروش‌های گذشته را وارد کنید', '/import', 'فایل فروش از نرم‌افزار حسابداری؛ اپ از فردا تحلیل می‌کند'],
    ] },
    { when: 'هر روز (۵ دقیقه)', steps: [
      ['فروش‌ها را ثبت کنید', '/sell', 'هر فروش، با نام یا موبایل مشتری اگر می‌دانید'],
      ['عدم خرید را ثبت کنید', '/sell#missed', 'اطلاعات تماس را فقط با اجازه متقاضی بگیرید'],
      ['برنامه تأییدشده امروز را بررسی کنید', '/#work-today', 'مسئول اقدام و موعد ثبت نتیجه را ببینید'],
      ['فقط با مجوز و رضایت، مشتری‌های قبلی را پیگیری کنید', '/#calls-h', 'فهرست و متن آماده است؛ پیامک یا واتس‌اپ با یک لمس'],
      ['مسائل بررسی‌شده را تأیید یا برای اصلاح برگردانید','/growth/diagnosis','پس از تأیید، راهکار هر مسئله را با مربی انتخاب کنید'],
      ['وضعیت بررسی مربی را ببینید', '/decisions', 'درخواست رضایت و نتیجه اقدام را پیگیری کنید'],
    ] },
    { when: 'هر هفته', steps: [
      ['هدف درآمد و سود را ببینید', '/goal', 'چقدر رسیده‌اید و چه کاری بیشترین سود را دارد'],
      ['گزارش فروشگاه را ببینید', '/report', 'فروش، سود، مشتری‌ها و کالاها در یک صفحه'],
    ] },
    { when: 'هر ماه', steps: [
      ['فایل خرید و هزینه را وارد کنید', '/import#booksfile-h', 'تا سود دقیق حساب شود، نه تخمینی'],
      ['اثر پیام‌ها و کمپین‌ها را ببینید', '/uplift', 'کدام کار واقعاً سود اضافه آورد'],
    ] },
  ] },
  { key: 'staff', title: 'کارمند فروش', who: 'صندوق‌دار فقط در صندوق فروش و درخواست ثبت می‌کند. پیگیری خارج از صندوق به مجوز نقش و رضایت مشتری نیاز دارد.', parts: [
    { when: 'هر روز', steps: [
      ['هر فروش را ثبت کنید', '/sell', 'برای خرید نقدی مهمان، نام و شماره لازم نیست'],
      ['پیشنهاد سر صندوق را بگویید', '/sell', 'اپ کالای مکمل را همان لحظه نشان می‌دهد'],
      ['فقط با مجوز و رضایت، مشتری‌های قبلی را پیگیری کنید', '/#calls-h', 'ویژه کارمند مجاز، خارج از صندوق محدود'],
    ] },
  ] },
  { key: 'support', title: 'مربی', who: 'وقتی فروشنده گیر کرد، به ترتیب این‌ها را ببینید؛ هر صفحه علت را به زبان ساده می‌گوید.', parts: [
    { when: 'آغاز همکاری', steps: [['تحلیل کسب‌وکار را ثبت کنید', '/support/diagnosis', 'فروشگاه را انتخاب کنید و گزارش جلسه را بنویسید یا از فایل متنی وارد کنید. پاسخ مالک اختیاری است.']] },
    { when: 'اگر مشکلی بود', steps: [
      ['وارد نمی‌شود', '/login', 'صفحه ورود علت را می‌گوید (رمز، اتصال دیتابیس، تنظیم‌های Vercel)'],
      ['عددها صفر یا قدیمی است', '/import', '«تازگی داده»: آخرین ورود و آخرین تحلیل شبانه کی بوده'],
      ['فایل وارد نشد', '/import', 'فهرست ورودها: هر ردیف ردشده با دلیلش'],
      ['پیام نرفت', '/settings', 'پیامک روشن است؟ مشتری رضایت داده؟ ساعت مجاز است؟'],
      ['وضعیت کل سامانه', '/status', 'کارهای شبانه، خطاها و صف پیام‌ها (فقط مالک)'],
    ] },
  ] },
];

/** «راهنما»: who does what, when, and where; and the few words the app uses, said simply. */
export default async function GuidePage() {
  const claims = await getSessionClaims('/guide');
  if (!claims) redirect('/');
  return (
    <main className="shell guide">
      <header className="topbar">
        <div>
          <h1>راهنمای کار با اپ</h1>
          <div className="muted">هر نفر، چه کاری، کِی و کجا. هر روز از «مسیر امروز» بالای صفحه اول شروع کنید.</div>
        </div>
        <div className="topbar-actions"><Link href="/" className="btn btn-primary">امروز</Link></div>
      </header>
      {claims.seller_role === 'owner' && <p><Link href="/service-review">انتخاب مسیر شروع و بررسی نتیجه دوره</Link></p>}
      <nav className="goal-tabs" aria-label="نقش">
        {ROLES.map((r) => <a key={r.key} href={`#${r.key}`} className="btn">{r.title}</a>)}
        <a href="#words" className="btn">واژه‌ها</a>
      </nav>
      {ROLES.map((r) => (
        <section key={r.key} id={r.key} className="card" aria-labelledby={`${r.key}-h`} style={{ marginBlockEnd: 16 }}>
          <div className="card-body" style={{ display: 'grid', gap: 10 }}>
            <h2 id={`${r.key}-h`} style={{ margin: 0 }}>{r.title}</h2>
            <p className="muted" style={{ margin: 0 }}>{r.who}</p>
            {r.parts.map((part) => (
              <div key={part.when} style={{ display: 'grid', gap: 6 }}>
                <h3 style={{ margin: 0, fontSize: 15 }}>{part.when}</h3>
                <ol className="today-steps">
                  {part.steps.map(([what, href, why]) => (
                    <li key={what}><Link href={href}><span className="step-mark" aria-hidden />{what}</Link><span className="muted">{why}</span></li>
                  ))}
                </ol>
              </div>
            ))}
          </div>
        </section>
      ))}
      <section id="words" className="card" aria-labelledby="words-h">
        <div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <h2 id="words-h" style={{ margin: 0 }}>واژه‌ها به زبان ساده</h2>
          <dl className="glossary">
            {GLOSSARY.map(([w, m]) => <div key={w}><dt>{w}</dt><dd>{m}</dd></div>)}
          </dl>
        </div>
      </section>
    </main>
  );
}
