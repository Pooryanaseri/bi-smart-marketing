import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDateTime, faInt } from '@/lib/format';
import { authProvider } from '@/lib/local-auth.mjs';
import { changeMember } from './actions';
import css from './team.module.css';

type Store = { id: string; name: string };
type Member = {
  id: string;
  name: string;
  phone: string | null;
  email: string | null;
  enabled: boolean;
  kind: 'lead' | 'agent';
  last: string | null;
  tasks: number;
  stores: (Store & { active: boolean; paused: boolean })[] | null;
};
type Board = {
  role: 'lead' | 'admin';
  stores: Store[] | null;
  people: Member[] | null;
  events: { at: string; action: string; actor: string; label: string; store: string | null }[] | null;
};
const labels: Record<string, string> = {
  'team.create': 'ایجاد حساب',
  'team.pause': 'تعلیق',
  'team.resume': 'فعال‌سازی',
  'team.assign': 'تخصیص فروشگاه',
  'team.detach': 'لغو تخصیص',
};
function MemberCard({ person: p, stores }: { person: Member; stores: Store[] }) {
  const assigned = p.stores ?? [];
  const available = stores.filter((s) => !assigned.some((a) => a.id === s.id));
  return (
    <article className="card card-body">
      <div className={css.line}>
        <h3>{p.name}</h3>
        <span className={'badge ' + (p.enabled ? 'neutral' : 'warning')}>{p.enabled ? 'فعال' : 'معلق'}</span>
        <span>{p.kind === 'lead' ? 'سرپرست پشتیبانی' : 'پشتیبان'}</span>
      </div>
      <div className={css.line}>
        <bdi>{p.phone}</bdi>
        <bdi>{p.email}</bdi>
      </div>
      <p className="muted">
        آخرین ورود ثبت‌شده · {p.last ? faDateTime(p.last) : 'هنوز وارد نشده'}
        {p.kind === 'agent' && <> · {faInt(p.tasks)} کار در ۳۰ روز گذشته</>}
      </p>
      {p.kind === 'agent' && (
        <>
          <h4>فروشگاه‌های تخصیص‌یافته</h4>
          {!assigned.length && <p className="muted">هنوز فروشگاهی به این حساب وصل نشده است.</p>}
          {assigned.map((s) => (
            <form key={s.id} action={changeMember} className={css.store}>
              <input type="hidden" name="person" value={p.id} />
              <input type="hidden" name="store" value={s.id} />
              <span>{s.name}</span>
              {p.enabled && s.active ? (
                <button className="btn" name="op" value="detach">
                  لغو تخصیص
                </button>
              ) : (
                <span>{s.paused ? 'معلق' : 'عضویت غیرفعال'}</span>
              )}
            </form>
          ))}
          {p.enabled && available.length > 0 && (
            <form action={changeMember} className={css.line}>
              <input type="hidden" name="person" value={p.id} />
              <select
                className="input"
                name="store"
                aria-label={'فروشگاه جدید برای ' + p.name}
                required
                defaultValue=""
              >
                <option value="" disabled>
                  انتخاب فروشگاه
                </option>
                {available.map((s) => (
                  <option key={s.id} value={s.id}>
                    {s.name} · {s.id.slice(0, 8)}
                  </option>
                ))}
              </select>
              <button className="btn btn-primary" name="op" value="assign">
                تخصیص فروشگاه
              </button>
            </form>
          )}
        </>
      )}
      <details className={css.manage}>
        <summary>{p.enabled ? 'تعلیق حساب' : 'فعال‌سازی دوباره'}</summary>
        <form action={changeMember}>
          <input type="hidden" name="person" value={p.id} />
          <p>
            {p.enabled
              ? 'دسترسی این عضو به تیم و فروشگاه‌های تخصیص‌یافته قطع می‌شود. سوابق او باقی می‌ماند.'
              : 'دسترسی‌های پیش از تعلیق با حفظ محدودیت‌های مالک برمی‌گردد.'}
          </p>
          <button name="op" className="btn" value={p.enabled ? 'pause' : 'resume'}>
            {p.enabled ? 'تأیید تعلیق' : 'تأیید فعال‌سازی'}
          </button>
        </form>
      </details>
    </article>
  );
}
export default async function TeamPage({ searchParams }: { searchParams: Promise<{ done?: string }> }) {
  const claims = await getSessionClaims('/kimia-team');
  if (!claims) redirect('/login');
  const data: Board | null | 'install' = await withTenant(claims, async (db) => {
    if (
      !(await db.query("SELECT to_regprocedure('public.kimia_team_board()') IS NOT NULL AS ready")).rows[0].ready
    )
      return 'install' as const;
    const level = (await db.query('SELECT public.support_role_live() AS role')).rows[0].role;
    if (!['lead', 'admin'].includes(level)) return null;
    return (await db.query('select public.kimia_team_board() as board')).rows[0].board;
  });
  const logout = (
    <form method="post" action="/api/logout">
      <button className="btn">خروج از حساب</button>
    </form>
  );
  if (!data || data === 'install')
    return (
      <main className="shell">
        <h1>تیم کیمیا</h1>
        <p className="notice">
          {data === 'install'
            ? 'به‌روزرسانی پایگاه دادهٔ مدیریت تیم هنوز نصب نشده است.'
            : 'دسترسی مدیریت تیم برای این حساب فعال نیست. اگر پشتیبان هستید، پس از تخصیص فروشگاه خارج شوید و دوباره وارد شوید.'}
        </p>
        {logout}
      </main>
    );
  const admin = data.role === 'admin',
    people = data.people ?? [],
    stores = data.stores ?? [],
    done = labels['team.' + (await searchParams).done];
  return (
    <main className={'shell ' + css.team}>
      <header className="topbar">
        <div>
          <h1>مدیریت تیم کیمیا</h1>
          <span className="muted">
            {admin ? 'مدیر اپ' : 'سرپرست پشتیبانی'} · {faInt(people.filter((p) => p.enabled).length)} عضو فعال در
            فهرست
          </span>
        </div>
        <nav className={css.line}>
          <Link className="btn btn-primary" href="/oversight">
            عملکرد و شکایت‌ها
          </Link>
          {admin && (
            <Link className="btn" href="/admin">
              مدیریت سرویس
            </Link>
          )}
          {logout}
        </nav>
      </header>
      {done && (
        <p role="status" className="notice">
          {done} انجام شد.{done === 'create' && ' عضو جدید از صفحهٔ ورود کیمیا کد یک‌بارمصرف می‌گیرد.'}
        </p>
      )}
      <section className="card card-body">
        <h2>افزودن عضو</h2>
        <p>
          موبایل، ایمیل یا هر دو را وارد کنید. برای هر عضو از اطلاعات تماس اختصاصی خودش استفاده کنید. هر دو راه
          ورود به همین حساب متصل می‌شوند.
        </p>
        {admin && (
          <p className="muted">
            سرپرست به عملکرد و شکایت‌های همهٔ فروشگاه‌ها دسترسی دارد. پشتیبان فقط به فروشگاه‌های تخصیص‌یافته دسترسی
            دارد.
          </p>
        )}
        <form className={css.create} action={changeMember}>
          <label>
            نام و نام خانوادگی
            <input className="input" name="name" minLength={2} maxLength={80} required />
          </label>
          <label>
            نقش
            <select className="input" name="kind">
              <option value="agent">پشتیبان</option>
              {admin && <option value="lead">سرپرست پشتیبانی</option>}
            </select>
          </label>
          <label>
            شماره همراه
            <input className="input" type="tel" name="phone" placeholder="09…" dir="ltr" autoComplete="off" />
          </label>
          <label>
            ایمیل
            <input
              className="input"
              type="email"
              name="email"
              dir="ltr"
              placeholder="name@example.com"
              autoComplete="off"
            />
          </label>
          {authProvider() === 'supabase' && (
            <label>
              شناسهٔ کاربر Supabase با اطلاعات تماس تأییدشده
              <input className="input" name="external" dir="ltr" required />
            </label>
          )}
          <button className="btn btn-primary" name="op" value="create">
            ایجاد حساب تیم
          </button>
        </form>
      </section>
      <section>
        <h2>اعضای تیم</h2>
        {!people.length && (
          <p className="notice">
            هنوز عضوی از این پنل اضافه نشده است. بعد از ساخت حساب پشتیبان، فروشگاه او را همین‌جا مشخص کنید.
          </p>
        )}
        <div className={css.grid}>
          {people.map((p) => (
            <MemberCard key={p.id} person={p} stores={stores} />
          ))}
        </div>
      </section>
      {!!data.events?.length && (
        <section className="card card-body">
          <h2>آخرین تغییرات تیم</h2>
          {data.events.map((e, i) => (
            <div key={i} className={css.store}>
              <span>
                {e.actor} · {labels[e.action]} · {e.label} {e.store && ' / ' + e.store}
              </span>
              <small>{faDateTime(e.at)}</small>
            </div>
          ))}
        </section>
      )}
    </main>
  );
}
