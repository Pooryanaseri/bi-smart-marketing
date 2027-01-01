import {sampleNames} from '@/lib/sample-names';
import { InviteForm } from '../invite-form';
import { Cases } from '../growth/handoff';
import { cases } from '@/modules/coaching/cases';
import { resetManagedPassword } from '../password-reset-actions';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDateTime, faInt } from '@/lib/format';
import { authProvider } from '@/lib/local-auth.mjs';
import { changeMember } from './actions';
import css from './team.module.css';

type Store = { id: string; name: string };
type Lead = Store & { enabled: boolean };
type Member = {
  supervisor: string | null;
  id: string;
  name: string;
  phone: string | null;
  email: string | null;
  enabled: boolean;
  kind: 'lead' | 'agent';
  last: string | null;
  full?:boolean;
  tasks: number;
  stores: (Store & { active: boolean; paused: boolean })[] | null;
};
type CapacityRow={coach_label:string|null;store_label:string|null;person:string;maximum:number|null;used:number;samples:{category:number;n:number;seconds:number;done:number}[]|null};
type Board = {
  loads?: CapacityRow[];
  shared?:Awaited<ReturnType<typeof cases>>;
  hierarchy: boolean;
  handoff?: boolean;
  pending?: {id:string; name:string; removed:boolean; members:string[]}[] | null;
  leads: Lead[] | null;
  role: 'lead' | 'admin';
  stores: Store[] | null;
  people: Member[] | null;
  events:
    | { at: string; action: string; actor: string; destination?: string; label: string; store: string | null }[]
    | null;
};
const labels: Record<string, string> = {
  'team.create': 'ایجاد حساب',
  'team.delete': 'حذف از تیم',
  'team.pause': 'تعلیق',
  'team.resume': 'فعال‌سازی',
  'team.assign': 'تخصیص فروشگاه',
  'team.handoff': 'واگذاری تیم',
  'team.transfer': 'تغییر مربی مسئول',
  'team.detach': 'لغو تخصیص',
};
function Handoff({ source, members, leads, later = false }: {
  source: string; members: Member[]; leads: Lead[]; later?: boolean;
}) {
  if (!members.length) return null;
  const choices = leads.filter(l => l.enabled && l.id !== source);
  return <div className={css.handoff}>
    <p>{faInt(members.length)} مربی · فروشگاه‌ها، مجوزها و وضعیت فعال یا معلق حفظ می‌شوند.</p>
    <ul>{members.map(m => <li key={m.id}>{m.name}{!m.enabled && ' (معلق)'}
      <input type="hidden" name="reports" value={m.id} /></li>)}</ul>
    {choices.length ? <>
      <label>سرپرست جایگزین
        <select name="supervisor" defaultValue="" required={later}>
          <option value="" disabled={later}>{later ? 'انتخاب سرپرست فعال' : 'بعداً از بخش واگذاری تیم انتخاب می‌کنم'}</option>
          {choices.map(l => <option key={l.id} value={l.id}>{l.name} · {l.id.slice(0,8)}</option>)}
        </select>
      </label>
      {later && <button className="btn btn-primary" type="submit">واگذاری همه به سرپرست منتخب</button>}
    </> : <p className="muted">برای واگذاری، ابتدا سرپرست دیگری ایجاد یا فعال کنید.</p>}
  </div>;
}

function MemberCard({
  admin,
  reports = [],
  person: p,
  stores,
  leads,
}: {
  admin: boolean;
  reports?: Member[];
  person: Member;
  stores: Store[];
  leads?: Lead[];
}) {
  const assigned = p.stores ?? [];
  const available = stores.filter((s) => !assigned.some((a) => a.id === s.id));
  return (
    <article className="card card-body">
      <div className={css.line}>
        <h3>{p.name}</h3>
        <span className={'badge ' + (p.enabled ? 'neutral' : 'warning')}>{p.enabled ? 'فعال' : 'معلق'}</span>
        <span>{p.kind === 'lead' ? 'سرپرست مربیان' : 'مربی'}</span>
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
          <p>مربی در هر فروشگاه فقط پرسش‌ها و پیگیری‌هایی را می‌بیند که مالک با او به اشتراک گذاشته است.</p>
          <h4>فروشگاه‌های تخصیص‌یافته</h4>
          {!assigned.length && <p className="muted">هنوز فروشگاهی به این حساب وصل نشده است.</p>}
          {assigned.map((s) => (
            <InviteForm key={s.id} action={changeMember} className={css.store}>
              <input type="hidden" name="person" value={p.id} />
              <input type="hidden" name="store" value={s.id} />
              <span>{s.name}</span>
              {p.enabled && s.active ? (
                <>
                  <input type="hidden" name="op" value="detach" />
                  <button type="submit" className="btn">
                    لغو تخصیص
                  </button>
                </>
              ) : (
                <span>{s.paused ? 'معلق' : 'عضویت غیرفعال'}</span>
              )}
            </InviteForm>
          ))}
          {p.enabled && p.full && <p>ظرفیت تکمیل است. برای تخصیص تازه، ظرفیت آزاد لازم است.</p>}
          {p.enabled && !p.full && available.length > 0 && (
            <InviteForm action={changeMember} className={css.line}>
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
              <input type="hidden" name="op" value="assign" />
              <button type="submit" className="btn btn-primary">
                تخصیص فروشگاه
              </button>
            </InviteForm>
          )}
        </>
      )}
      {leads && p.kind === 'agent' && (p.supervisor || leads.some((l) => l.enabled)) && (
        <details className={css.manage}>
          <summary>تغییر مربی مسئول</summary>
          <InviteForm action={changeMember} className={css.line}>
            <input type="hidden" name="person" value={p.id} />
            <select
              className="input"
              name="supervisor"
              aria-label={'مسئول جدید ' + p.name}
              required
              defaultValue=""
            >
              <option value="" disabled>
                انتخاب مسئول جدید
              </option>
              {p.supervisor && <option value="admin">مستقیم زیر نظر مدیر اپ</option>}
              {leads
                .filter((l) => l.enabled && l.id !== p.supervisor)
                .map((l) => (
                  <option key={l.id} value={l.id}>
                    {l.name} · {l.id.slice(0, 8)}
                  </option>
                ))}
            </select>
            <input type="hidden" name="op" value="transfer" />
            <button type="submit" className="btn btn-primary">
              انتقال با حفظ فروشگاه‌ها
            </button>
          </InviteForm>
        </details>
      )}
      {authProvider()==='local'&&p.enabled&&<details className={css.manage}><summary>ساخت پیوند تازه</summary><InviteForm action={resetManagedPassword} className={css.store}><input type="hidden" name="person" value={p.id}/><p className="muted">نشست‌های قبلی و پیوند پیشین لغو می‌شوند. پیوند جدید را فقط به این عضو بدهید.</p><button className="btn">بازنشانی رمز</button></InviteForm></details>}
      <details className={css.manage}>
        <summary>{p.enabled ? 'تعلیق حساب' : 'فعال‌سازی دوباره'}</summary>
        <InviteForm action={changeMember}>
          <input type="hidden" name="person" value={p.id} />
          <p>
            {p.enabled
              ? 'دسترسی این عضو به تیم و فروشگاه‌های تخصیص‌یافته قطع می‌شود. سوابق او باقی می‌ماند.'
              : 'دسترسی‌های پیش از تعلیق با حفظ محدودیت‌های مالک برمی‌گردد.'}
          </p>
          {admin && p.enabled && p.kind === 'lead' && leads &&
            <Handoff source={p.id} members={reports} leads={leads} />}
          <input type="hidden" name="op" value={p.enabled ? 'pause' : 'resume'} />
          <button type="submit" className="btn">
            {p.enabled ? 'تأیید تعلیق' : 'تأیید فعال‌سازی'}
          </button>
        </InviteForm>
      </details>
      {admin && (
        <details className={css.remove}>
          <summary>حذف {p.kind === 'lead' ? 'سرپرست' : 'مربی'} از تیم</summary>
          <InviteForm action={changeMember}>
            <input type="hidden" name="op" value="delete" />
            <input type="hidden" name="person" value={p.id} />
            <p>دسترسی {p.name} قطع می‌شود. سوابق حفظ می‌شوند و شناسه ورود برای ثبت دوباره آزاد نمی‌شود. برای قطع موقت، تعلیق را انتخاب کنید.</p>
            {p.kind === 'lead'
              ? <>{reports.length > 0 && <p>تا زمان واگذاری، مربیان زیر نظر مدیر اپ خواهند بود.</p>}
                  {leads && <Handoff source={p.id} members={reports} leads={leads} />}</>
              : <p>تخصیص {faInt(assigned.length)} فروشگاه و دسترسی مربی رشد لغو می‌شود. در صورت نیاز مربی جایگزین تعیین کنید.</p>}
            <label><input type="checkbox" name="confirm" required value={p.id} /> حذف {p.name} از تیم را تأیید می‌کنم</label>
            <button type="submit" className="btn">تأیید حذف از تیم</button>
          </InviteForm>
        </details>
      )}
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
    const result: Board = (await db.query('select public.kimia_team_board() as board')).rows[0].board;
    if((await db.query("select to_regprocedure('app.capacity_list()') is not null ready")).rows[0].ready){
      result.loads=(await db.query<CapacityRow>('select * from app.capacity_list() order by person')).rows;
      for(const person of result.people??[]){
        const l=result.loads.find(x=>x.person===person.id);
        person.full=l?.maximum!=null&&l.used>=l.maximum;
      }
    }
    result.shared=await cases(db,'team');
    return result.hierarchy ? result : ('install' as const);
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
            : 'دسترسی مدیریت تیم برای این حساب فعال نیست. اگر مربی هستید، پس از تخصیص فروشگاه خارج شوید و دوباره وارد شوید.'}
        </p>
        {logout}
      </main>
    );
  const admin = data.role === 'admin',
    people = data.people ?? [],
    stores = data.stores ?? [],
    leads = data.leads ?? [],
    agents = people.filter((p) => p.kind === 'agent'),
    done = labels['team.' + (await searchParams).done];
  const groups = admin
    ? [
        { id: 'direct', title: 'مربیان مستقیم مدیر اپ', members: agents.filter((p) => !p.supervisor) },
        ...leads.map((l) => ({
          id: l.id,
          title: 'تیم ' + l.name + (l.enabled ? '' : ' · سرپرست غیرفعال'),
          members: agents.filter((p) => p.supervisor === l.id),
        })),
      ]
    : [{ id: 'mine', title: 'مربیان من', members: agents }];
  return (
    <main className={'shell ' + css.team}>
      <header className="topbar">
        <div>
          <h1>مدیریت تیم کیمیا</h1>
          <span className="muted">
            {admin ? 'مدیر اپ' : 'سرپرست مربیان'} · {faInt(people.filter((p) => p.enabled).length)} عضو فعال در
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
      {!!data.loads?.length&&<section className="card card-body"><h2>ظرفیت مربیان</h2>
        <small>سقف تعداد فروشگاه با عضویت فعال را مدیر اپ تعیین می‌کند. صفر یعنی توقف واگذاری جدید. کاهش سقف دسترسی‌های قبلی را لغو نمی‌کند. تا تعیین سقف محدودیتی اعمال نمی‌شود.</small>
        {data.loads.map(l=>{
          const person=people.find(p=>p.id===l.person);
          return <details key={l.person}><summary>{person?.name??l.coach_label??'مربی فروشگاه'}{l.store_label&&' · '+l.store_label} · <bdi>{l.person.slice(-8)}</bdi> · {faInt(l.used)} فعال · {l.maximum===null?'سقف تعیین نشده':'سقف '+faInt(l.maximum)+(l.used>l.maximum?' · بالاتر از ظرفیت':l.used===l.maximum?' · تکمیل':' · '+faInt(l.maximum-l.used)+' جای آزاد')}</summary>
          {admin&&<InviteForm action={changeMember} className={css.line}>
            <input type="hidden" name="op" value="capacity"/><input type="hidden" name="person" value={l.person}/>
            <label>حداکثر فروشگاه فعال<input required className="input" name="capacity" inputMode="numeric" defaultValue={l.maximum??''}/></label>
            <button className="btn">ذخیره ظرفیت</button>
          </InviteForm>}
          <p>نمونه‌های اختیاری ۳۰ روز گذشته · جدا از مجموع زمان کار و حقوق</p>
          {l.samples?.map(s=><p key={s.category}>{sampleNames[s.category]} · {faInt(s.done)} موفق از {faInt(s.n)} تلاش · {faInt(Math.round(s.seconds/60))} دقیقه</p>)??'نمونه‌ای ثبت نشده است.'}
          </details>
        })}</section>}
      <div id="coach-cases"><Cases rows={data.shared??null} admin={admin} names={Object.fromEntries(agents.map(p=>[p.id,p.name]))}/></div>
      {done && (
        <p role="status" className="notice">
          {done} انجام شد.

        </p>
      )}
      {admin && !!data.pending?.length && <section>
        <h2>واگذاری تیم‌های بدون سرپرست فعال</h2>
        <p>فقط اعضایی منتقل می‌شوند که هنوز به سرپرست دیگری واگذار نشده‌اند. برای انتقال تکی از کارت هر مربی استفاده کنید.</p>
        <div className={css.grid}>
          {data.pending.map(group => <section key={group.id} className="card card-body">
            <h3>تیم {group.name} · {group.removed ? 'سرپرست حذف‌شده' : 'سرپرست معلق'}</h3>
            <InviteForm action={changeMember}>
              <input type="hidden" name="op" value="handoff" />
              <input type="hidden" name="person" value={group.id} />
              <Handoff source={group.id} members={agents.filter(a=>group.members.includes(a.id))} leads={leads} later />
            </InviteForm>
          </section>)}
        </div>
      </section>}
      <section className="card card-body">
        <h2>افزودن عضو</h2>
        <p>
          موبایل، ایمیل یا هر دو را وارد کنید. برای هر عضو از اطلاعات تماس اختصاصی خودش استفاده کنید. هر دو راه
          ورود به همین حساب متصل می‌شوند.
        </p>
        {admin && (
          <p className="muted">
            سرپرست به عملکرد و شکایت‌های همهٔ فروشگاه‌ها دسترسی دارد. مربی فقط به فروشگاه‌های تخصیص‌یافته دسترسی
            دارد.
          </p>
        )}
        <InviteForm className={css.create} action={changeMember}>
          <label>
            نام و نام خانوادگی
            <input className="input" name="name" minLength={2} maxLength={80} required />
          </label>
          <label>
            نقش و مسئول مستقیم
            <select className="input" name="kind">
              <option value="agent">{admin ? 'مربی مستقیم مدیر اپ' : 'مربی تیم من'}</option>
              {admin && <option value="lead">سرپرست مربیان</option>}
              {admin &&
                leads
                  .filter((l) => l.enabled)
                  .map((l) => (
                    <option key={l.id} value={'agent:' + l.id}>
                      مربی تیم {l.name} · {l.id.slice(0, 8)}
                    </option>
                  ))}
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
          {authProvider() === 'local' && <p>بعد از ثبت، پیوند خصوصی را فقط به عضو جدید بدهید تا رمز را خودش تعیین کند.</p>}
          {authProvider() === 'supabase' && (
            <label>
              شناسهٔ کاربر Supabase با اطلاعات تماس تأییدشده
              <input className="input" name="external" dir="ltr" required />
            </label>
          )}
          <input type="hidden" name="op" value="create" />
          <button type="submit" className="btn btn-primary">
            ایجاد حساب تیم
          </button>
        </InviteForm>
      </section>
      {admin && (
        <section>
          <h2>سرپرستان مربیان · {faInt(leads.length)}</h2>
          <p className="muted">
            هر سرپرست اعضای تیم خودش را مدیریت می‌کند. با تعلیق سرپرست، اعضای تیم او همچنان فعال می‌مانند و مدیر
            می‌تواند آن‌ها را منتقل کند.
          </p>
          <div className={css.grid}>
            {people
              .filter((p) => p.kind === 'lead')
              .map((p) => (
                <MemberCard admin={admin} leads={data.handoff ? leads : undefined} reports={agents.filter(a => a.supervisor === p.id)} key={p.id} person={p} stores={stores} />
              ))}
          </div>
        </section>
      )}
      {groups.map((g) => (
        <section key={g.id}>
          <h2>
            {g.title} · {faInt(g.members.length)}
          </h2>
          {!g.members.length && <p className="muted">هنوز مربی‌ای به این گروه اضافه نشده است.</p>}
          <div className={css.grid}>
            {g.members.map((p) => (
              <MemberCard
                admin={admin}
                key={p.id}
                person={p}
                stores={stores}
                leads={admin ? leads : undefined}
              />
            ))}
          </div>
        </section>
      ))}
      {!!data.events?.length && (
        <section className="card card-body">
          <h2>آخرین تغییرات تیم</h2>
          {data.events.map((e, i) => (
            <div key={i} className={css.store}>
              <span>
                {e.actor} · {labels[e.action]} · {e.label} {e.destination && ' ← ' + e.destination}{' '}
                {e.store && ' / ' + e.store}
              </span>
              <small>{faDateTime(e.at)}</small>
            </div>
          ))}
        </section>
      )}
    </main>
  );
}
