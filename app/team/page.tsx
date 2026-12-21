import { resetManagedPassword } from '../password-reset-actions';
import { SupportAccess } from './support-access';
import { PosAccess } from './pos-access';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { authProvider, displayIdentifier } from '@/lib/local-auth.mjs';
import { listTeam, ROLE_FA } from '@/modules/team';
import { supportWeekSummary } from '@/modules/support';
import { analyticsAsOf } from '@/lib/as-of';
import { inviteMemberAction, memberNameAction, memberStatusAction } from '../actions';

export const dynamic = 'force-dynamic';

/** Who may log in to this store (local login, 0115): the owner adds an email, the person logs in with a code. */
export default async function TeamPage({searchParams}:{searchParams:Promise<{permissions?:string}>}) {
  const claims = await getSessionClaims('/team');
  if (!claims) redirect('/');
  if (claims.seller_role !== 'owner') redirect('/');
  const local = authProvider() === 'local';
  const { team, week } = await withTenant(claims, async (db) => ({ team: await listTeam(db), week: await supportWeekSummary(db, analyticsAsOf()) }));
  const hasSupport = team.some((m) => m.role === 'support' && m.status === 'active');

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تیم</h1>
          <div className="muted">چه کسانی می‌توانند وارد این فروشگاه شوند · هر تغییر در سابقه ممیزی ثبت می‌شود</div>
        </div>
        <div className="topbar-actions"><Link href="/settings" className="btn">تنظیمات</Link></div>
      </header>
      <p><Link className="btn" href="/care">تماس با سرپرست، شکایت و مشاهده عملکرد</Link></p>
      {(await searchParams).permissions==='saved' && <p role="status" className="notice">مجوزهای پشتیبان ذخیره شد.</p>}
      <SupportAccess team={team}/>
      <p className="notice">برای صندوق‌دار، حساب کارمند را به «فقط صندوق» محدود کنید. سپس در <Link href="/settings/branches">شعبه‌ها و صندوق‌ها</Link> دستگاه را متصل کنید و از حساب مالک خارج شوید.</p>

      {!local ? (
        <>
          <p className="notice">ورود با Supabase تنظیم شده است؛ اعضا را در Supabase اضافه کنید و عضویتشان را در جدول seller_members ثبت کنید.</p>
          <section className="section" aria-labelledby="names-h">
            <div className="section-head"><h2 id="names-h">نام اعضا در تیم فروش</h2></div>
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">نقش</th><th scope="col">نام در تیم فروش</th></tr></thead>
              <tbody>{team.map((m) => (
                <tr key={m.user_id}>
                  <td>{ROLE_FA[m.role] ?? m.role}<PosAccess member={m} />{m.is_me && <span className="muted"> (شما)</span>}</td>
                  <td><MemberNameForm id={m.user_id} name={m.display_name} /></td>
                </tr>
              ))}</tbody>
            </table></div></div>
          </section>
        </>
      ) : (
        <>
          <section className="section" aria-labelledby="add-h">
            <div className="section-head"><h2 id="add-h">افزودن عضو</h2></div>
            <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
              <p className="muted" style={{ margin: 0 }}>
                شماره همراه یا ایمیل و برای حساب تازه، رمز اولیه را وارد کنید. رمز را خصوصی به عضو بدهید تا در اولین ورود رمز شخصی خود را تعیین کند. برای حساب موجود، رمز اولیه را خالی بگذارید.
                «کارمند» فروش و مشتری‌ها را می‌بیند؛ تصمیم‌های پرخطر (قیمت، تخفیف، پیام انبوه، نسیه) فقط با «مالک» است.
                مجوزهای کاری پشتیبان جدید به‌صورت پیش‌فرض باز است، از جمله مشاهده اطلاعات مشتری، سود و اطلاعات مالیاتی. پس از افزودن، مجوزها را از بخش دسترسی پشتیبان‌ها تنظیم کنید.
              </p>
              <form action={inviteMemberAction} className="inline-form">
                <input type="text" name="email" required maxLength={254} placeholder="۰۹۱۲۱۲۳۴۵۶۷ یا name@example.ir" aria-label="شماره همراه یا ایمیل" dir="ltr" />
                <select name="role" defaultValue="staff" aria-label="نقش">
                  <option value="staff">کارمند</option>
                  <option value="owner">مالک</option>
                  <option value="support">پشتیبان</option>
                </select>
                <input name="initial_password" type="password" autoComplete="new-password" minLength={15} maxLength={512} dir="ltr" placeholder="رمز اولیه حساب تازه" aria-label="رمز اولیه حساب تازه"/><button type="submit" className="btn btn-primary">افزودن</button>
              </form>
            </div></div>
          </section>

          <section className="section" aria-labelledby="list-h">
            <div className="section-head"><h2 id="list-h">اعضا</h2></div>
            <div className="card"><div className="table-wrap"><table className="table-stack">
              <thead><tr><th scope="col">شماره یا ایمیل</th><th scope="col">نام در تیم فروش</th><th scope="col">نقش</th><th scope="col">وضعیت</th><th scope="col">از</th><th scope="col" /></tr></thead>
              <tbody>{team.map((m) => (
                <tr key={m.user_id}>
                  <td>{m.email ? <bdi dir="ltr">{displayIdentifier(m.email)}</bdi> : <span className="muted">شماره یا ایمیل ورود ثبت نشده (با «افزودن» بدهید)</span>}{m.is_me && <span className="muted"> (شما)</span>}</td>
                  <td><MemberNameForm id={m.user_id} name={m.display_name} /></td>
                  <td>
                    {ROLE_FA[m.role] ?? m.role}<PosAccess member={m} />
                  </td>
                  <td>{m.status === 'active' ? 'فعال' : 'بدون دسترسی'}</td>
                  <td>{faDate(m.created_at)}</td>
                  <td>{!m.is_me && m.role==='staff'&&m.status==='active'&&<details><summary>بازنشانی رمز</summary><form action={resetManagedPassword} className="inline-form"><input type="hidden" name="route" value="team"/><input type="hidden" name="person" value={m.user_id}/><input name="initial_password" type="password" autoComplete="new-password" minLength={15} maxLength={512} required dir="ltr" aria-label="رمز اولیه جدید"/><button className="btn">تعیین رمز اولیه جدید</button></form></details>}{!m.is_me && (
                    <form action={memberStatusAction} className="inline-form">
                      <input type="hidden" name="userId" value={m.user_id} />
                      <input type="hidden" name="status" value={m.status === 'active' ? 'revoked' : 'active'} />
                      <button type="submit" className="btn">{m.status === 'active' ? 'برداشتن دسترسی' : 'بازگرداندن دسترسی'}</button>
                    </form>
                  )}</td>
                </tr>
              ))}</tbody>
            </table></div></div>
            <p className="muted">با برداشتن دسترسی، آن شخص همان لحظه از همه دستگاه‌ها خارج می‌شود.</p>
            {hasSupport && <p className="muted">کار پشتیبان این هفته: {faInt(week.tasks)} کار، {faInt(week.minutes)} دقیقه (از «میز پشتیبان»).</p>}
          </section>
        </>
      )}
    </main>
  );
}

/** What the team board calls a member (0146). */
function MemberNameForm({ id, name }: { id: string; name: string | null }) {
  return (
    <form action={memberNameAction} className="inline-form">
      <input type="hidden" name="userId" value={id} />
      <label className="sr-only" htmlFor={`name-${id}`}>نام</label>
      <input id={`name-${id}`} name="name" defaultValue={name ?? ''} maxLength={40} placeholder="مثلاً علی" style={{ inlineSize: 110 }} />
      <button type="submit" className="btn">ذخیره</button>
    </form>
  );
}
