import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { GLOSSARY } from '@/lib/plain-words.mjs';

export const dynamic = 'force-dynamic';

type Step = [string, string, string];                  // what to do, where, why (one short line)
const ROLES: { key: string; title: string; who: string; parts: { when: string; steps: Step[] }[] }[] = [
  { key: 'owner', title: 'مالک فروشگاه', who: 'شما تصمیم می‌گیرید؛ اپ پیشنهاد می‌دهد و هیچ پیام یا تخفیف مهمی را بدون تأیید شما نمی‌فرستد.', parts: [
    { when: 'روز اول (یک بار)', steps: [
      ['مسیر شروع را ببینید','/service-review','اگر پشتیبان جلسه را ثبت کرده، همان توافق را ادامه دهید. بدون سابقه، ورود فایل و تعیین هدف مالی اجباری نیست.'],
      ['نوع فروشگاه را انتخاب کنید', '/settings#profile-h', 'منو و پیشنهادها برای صنف شما چیده می‌شود'],
      ['کالاها را وارد کنید', '/products', 'یکی‌یکی، یا یکجا با فایل از «ورود داده»'],
      ['اگر سابقه دارید فایل را وارد کنید', '/import', 'فایل فروش از نرم‌افزار حسابداری؛ اپ از فردا تحلیل می‌کند'],
    ] },
    { when: 'هر روز (۵ دقیقه)', steps: [
      ['فروش‌ها را ثبت کنید', '/sell', 'بدون شماره هم می‌توان فروش نقدی ثبت کرد'],
      ['کار امروز را انجام دهید', '/#daily', 'نتیجه یا مانع را ثبت کنید. اگر کاری به صندوق واگذار شده، آن را دوباره انجام ندهید.'],
      ['موعدها و درخواست‌ها را بررسی کنید', '/follow-ups', 'فهرست و متن آماده است؛ پیامک یا واتس‌اپ با یک لمس'],
      ['به پیشنهادهای منتظر جواب بدهید', '/#dec-h', 'تأیید یا رد؛ هر پیشنهاد دلیلش را می‌گوید'],
    ] },
    { when: 'هر هفته', steps: [
      ['درآمد و سود را با هدف دوره مقایسه کنید', '/goal', 'چقدر رسیده‌اید و چه کاری بیشترین سود را دارد'],
      ['گزارش فروشگاه را ببینید', '/report', 'فروش، سود، مشتری‌ها و کالاها در یک صفحه'],
    ] },
    { when: 'هر ماه', steps: [
      ['فایل خرید و هزینه را وارد کنید', '/import#booksfile-h', 'تا سود دقیق حساب شود، نه تخمینی'],
      ['اثر پیام‌ها و کمپین‌ها را ببینید', '/uplift', 'کدام کار واقعاً سود اضافه آورد'],
    ] },
  ] },
  { key: 'staff', title: 'کارمند فروش', who: 'شما فروش و درخواست را ثبت می‌کنید. تصمیم‌های پولی با مالک است.', parts: [
    { when: 'هر روز', steps: [
      ['خرید ناشناس یا شناسایی‌شده','/sell','برای فروش ناشناس مشخصات را خالی بگذارید. برای نسیه یا ثبت راه آشنایی شماره واقعی لازم است. رضایت پیامک جداست.'],
      ['صندوق شعبه و آفلاین','/pos','فقط روی دستگاه متصل به شعبه. پس از اتصال، انتقال فاکتورها را بررسی کنید و فروش را دوباره ثبت نکنید.'],
      ['هر فروش را ثبت کنید', '/sell', 'شماره واقعی را فقط با اجازه مشتری ثبت کنید'],
      ['پیشنهاد سر صندوق را بگویید', '/sell', 'اپ کالای مکمل را همان لحظه نشان می‌دهد'],
      ['درخواست‌های باز را بررسی کنید','/inquiries#manual-h','پیگیری مجاز را در همان درخواست ثبت کنید. اگر فقط صندوق دارید، از همان صندوق استفاده کنید.'],
    ] },
  ] },
  { key: 'support', title: 'پشتیبان', who: 'وقتی فروشنده گیر کرد، به ترتیب این‌ها را ببینید؛ هر صفحه علت را به زبان ساده می‌گوید.', parts: [
    { when: 'جلسه و پیگیری', steps:[
      ['شروع جلسه','/support','از مالک یک مثال واقعی بگیرید. یک مانع و علت جایگزین را بررسی کنید. اگر شاهد ندارید، یک مشاهده کم‌هزینه انتخاب کنید.'],
      ['توافق و اجرا','/support','مسئول، روش ثبت و تاریخ مرور را تعیین کنید. جلسه ناقص را پیش‌نویس نگه دارید. پس از تغییر اقدام دوباره تأیید بگیرید.'],
      ['مرور نتیجه','/support','اجرای کار، نشانه و فروش ثبت‌شده را جدا ببینید. پیش از تکرار روش ناموفق، تغییر بعدی را بنویسید.']
    ] },
    { when: 'اگر مشکلی بود', steps: [
      ['وارد نمی‌شود', '/login', 'پیام خطا را بدون دریافت رمز مشتری بررسی کنید.'],
      ['عددها صفر یا قدیمی است', '/import', '«تازگی داده»: آخرین ورود و آخرین تحلیل شبانه کی بوده'],
      ['فایل وارد نشد', '/import', 'فهرست ورودها: هر ردیف ردشده با دلیلش'],
      ['پیام نرفت', '/settings', 'پیامک روشن است؟ مشتری رضایت داده؟ ساعت مجاز است؟'],
      ['وضعیت کل سامانه', '/status', 'کارهای شبانه، خطاها و صف پیام‌ها با دسترسی مجاز'],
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
      {claims.seller_role === 'owner' && <p><Link href="/service-review">مالک فروشگاه: انتخاب مسیر شروع و بررسی نتیجه دوره</Link></p>}
      <nav className="goal-tabs" aria-label="نقش">
        {ROLES.map((r) => <a key={r.key} href={`#${r.key}`} className="btn">{r.title}</a>)}
        <a href="#words" className="btn">واژه‌ها</a>
      </nav>
      {ROLES.map((r) => (
        <details open={claims.seller_role===r.key} key={r.key} id={r.key} className="card" aria-labelledby={`${r.key}-h`} style={{ marginBlockEnd: 16 }}>
          <summary className="card-body" id={`${r.key}-h`}>{r.title}</summary><div className="card-body" style={{ display: 'grid', gap: 10 }}>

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
        </details>
      ))}
      <details id="words" className="card"><summary className="card-body">واژه‌ها</summary>
        <div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <h2 id="words-h" style={{ margin: 0 }}>واژه‌ها به زبان ساده</h2>
          <dl className="glossary">
            {GLOSSARY.map(([w, m]) => <div key={w}><dt>{w}</dt><dd>{m}</dd></div>)}
          </dl>
        </div>
      </details>
    </main>
  );
}
